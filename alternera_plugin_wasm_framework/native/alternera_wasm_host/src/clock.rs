//! What ends a call at its deadline: a thread that looks at the clock.
//!
//! A module compiled with time checks asks in every loop and function
//! whether its time is up (Wasmtime's epoch), which costs a language's guest
//! about a quarter of its time. A shipped module is compiled without them.
//! Its memory is closed instead once its deadline has passed
//! (`mprotect(PROT_NONE)`): an interpreter reads its memory all the time, so
//! the next read traps. A guest that loops without touching its memory is
//! not stopped here: the node kills the process, or the process ends itself
//! (`LAST_RESORT_MS`) if its node is gone.
//!
//! Native code reads guest memory too: Wasmtime's `memory.copy` and
//! `memory.fill`, WASI, this program's own copies. A fault there is no trap
//! and would end the process, so `reopen` opens the piece it needs and lets
//! it go on. The rest stays closed, and the guest traps once it runs again.

use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

/// How often the clock is looked at: a guest is stopped about this long
/// after its deadline.
const TICK_MS: u64 = 2;
/// How much a fault in native code opens: a multiple of every page size.
const PIECE: usize = 64 * 1024;

/// A guest that runs on for this long past its deadline ends the process. The
/// node kills it long before; one without a node would run forever. What it
/// waited for the node does not count.
const LAST_RESORT_MS: u64 = 5_000;

const CLOSED: i32 = libc::PROT_NONE;
const OPEN: i32 = libc::PROT_READ | libc::PROT_WRITE;

struct Guard {
    base: usize,
    len: usize,
    deadline: Instant,
    /// The guest waits for an answer from the node.
    waiting: bool,
    /// Since when it runs: its start, or the last answer it got.
    running_since: Instant,
    closed: bool,
    fired: bool,
}

/// The calls guarded, a nested one above the call it came from. Only the
/// last one's guest runs, so only its memory is closed.
static GUARDS: Mutex<Vec<Guard>> = Mutex::new(Vec::new());

/// The memory that is closed, for `reopen`, which runs in a signal handler
/// and takes no lock. Written before the memory closes and after it opens,
/// with `GUARDS` held.
static CLOSED_BASE: AtomicUsize = AtomicUsize::new(0);
static CLOSED_LEN: AtomicUsize = AtomicUsize::new(0);

impl Guard {
    fn close(&mut self) {
        if self.len == 0 {
            return;
        }
        CLOSED_BASE.store(self.base, SeqCst);
        // What is closed already stays known: `len` may have gone down.
        CLOSED_LEN.fetch_max(self.len, SeqCst);
        // One that fails is tried again at the next tick.
        unsafe { libc::mprotect(self.base as *mut _, self.len, CLOSED) };
        self.closed = true;
        self.fired = true;
    }

    fn open(&mut self) {
        if !self.closed {
            return;
        }
        // Never past what the guest has (`resized`, `unguard`).
        let len = CLOSED_LEN.load(SeqCst).min(self.len);
        if unsafe { libc::mprotect(self.base as *mut _, len, OPEN) } != 0 {
            crate::fail("a guest's memory could not be opened again");
        }
        CLOSED_LEN.store(0, SeqCst);
        self.closed = false;
    }
}

/// Guards the guest about to run, whose memory is `len` bytes at `base`: 0
/// for one with time checks, which ends by them.
pub fn guard(base: usize, len: usize, deadline: Instant) {
    let mut guards = GUARDS.lock().unwrap();
    if let Some(below) = guards.last_mut() {
        below.open();
    }
    let running_since = Instant::now();
    guards.push(Guard { base, len, deadline, waiting: false, running_since, closed: false, fired: false });
}

/// Ends the last guard, its memory, now `len` bytes, open again; whether its
/// time ran out.
pub fn unguard(len: usize) -> bool {
    let mut guards = GUARDS.lock().unwrap();
    let mut last = guards.pop().expect("a guard");
    last.len = len;
    last.open();
    last.fired
}

/// The running guest's memory is `len` bytes.
pub fn resized(len: usize) {
    if let Some(guard) = GUARDS.lock().unwrap().last_mut() {
        guard.len = len;
    }
}

/// A memory of the running guest's store is about to be `len` bytes: the
/// guest's own, or the heap the runtime keeps caught exceptions in, which the
/// store does not tell apart. So the guard only grows. Closing what is not
/// there yet changes nothing: the growth opens it, and the next tick closes it.
pub fn growing(len: usize) {
    if let Some(guard) = GUARDS.lock().unwrap().last_mut() {
        // A module with time checks has no memory to close.
        if guard.len > 0 {
            guard.len = guard.len.max(len);
        }
    }
}

/// Whether the last guest waits for the node, which may take past its
/// deadline to answer.
pub fn waiting(waiting: bool) {
    if let Some(guard) = GUARDS.lock().unwrap().last_mut() {
        guard.waiting = waiting;
        guard.running_since = Instant::now();
    }
}

/// Starts the clock: `tick` each time, then the last guard's memory is
/// closed if its time is up, again each time, since `reopen` may have opened
/// some of it.
pub fn start(tick: impl Fn() + Send + 'static) {
    handle_faults();
    thread::Builder::new()
        .name("clock".into())
        .spawn(move || loop {
            thread::sleep(Duration::from_millis(TICK_MS));
            tick();
            if let Some(guard) = GUARDS.lock().unwrap().last_mut() {
                let now = Instant::now();
                if now >= guard.deadline {
                    guard.close();
                    let on = now.saturating_duration_since(guard.deadline.max(guard.running_since));
                    if !guard.waiting && on >= Duration::from_millis(LAST_RESORT_MS) {
                        crate::fail("a guest could not be stopped");
                    }
                }
            }
        })
        .expect("the clock thread");
}

/// Installed before the first engine: Wasmtime's own handler takes the
/// traps of compiled code and hands this one every other fault.
fn handle_faults() {
    for signal in [libc::SIGSEGV, libc::SIGBUS] {
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_flags = libc::SA_SIGINFO | libc::SA_NODEFER | libc::SA_ONSTACK;
            action.sa_sigaction = reopen as *const () as usize;
            libc::sigemptyset(&mut action.sa_mask);
            if libc::sigaction(signal, &action, std::ptr::null_mut()) != 0 {
                crate::fail("the fault handler could not be installed");
            }
        }
    }
}

/// A fault outside compiled code. In closed guest memory: opens the piece
/// and returns, which runs the instruction again. Anywhere else it is a real
/// fault, and ends the process as it would have without this handler.
extern "C" fn reopen(signal: i32, info: *mut libc::siginfo_t, _context: *mut libc::c_void) {
    let (base, len) = (CLOSED_BASE.load(SeqCst), CLOSED_LEN.load(SeqCst));
    let at = (unsafe { (*info).si_addr() } as usize).wrapping_sub(base);
    if at < len {
        let from = at - at % PIECE;
        let size = PIECE.min(len - from);
        if unsafe { libc::mprotect((base + from) as *mut _, size, OPEN) } == 0 {
            return;
        }
    }
    unsafe { libc::signal(signal, libc::SIG_DFL) };
}
