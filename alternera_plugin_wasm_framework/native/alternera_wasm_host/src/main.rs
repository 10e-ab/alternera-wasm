//! The WebAssembly host of the framework's port runtime
//! (`PluginWasmFramework.Runtime.Port`): Wasmtime in an OS process of its
//! own, so a fault, a hang or a compiler bug costs this process and never
//! the BEAM.
//!
//! Modes:
//!
//! * `serve [options]`: the port loop. Frames on stdin and stdout, each a
//!   4-byte big-endian length and its bytes (Erlang's `{:packet, 4}`). One
//!   call at a time, strictly alternating: the host speaks only to answer
//!   a frame or, inside a call, to ask for a host call, a piece of a body
//!   or more memory. Calls that arrive while the host waits for a host
//!   call's answer are nested calls, run in a store of their own on this
//!   thread.
//!   An instance may be kept after its call for the next one with the same
//!   label (`KEPT`), when its guest promises that the call left nothing.
//! * `compile IN OUT [options]`: compiles the module at IN, checks its
//!   exports and its interface version in a throwaway instance, and writes
//!   the compiled form to OUT. Answers one line on stdout.
//! * `version`: Wasmtime's version and the protocol's.
//!
//! Standard error carries this program's own diagnostics only. A guest's
//! standard streams go nowhere.
//!
//! The protocol is described in the framework's `docs/internals.adoc`
//! ("The port runtime"); `Runtime.Port` is the other side.

use std::collections::HashMap;
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::Path;
use std::process::exit;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

mod clock;

use wasmtime::{
    Caller, Config, Engine, Extern, InstanceAllocationStrategy, InstancePre, Linker, Module,
    OptLevel, PoolingAllocationConfig, ResourceLimiter, Store, Trap, UpdateDeadline, Val,
};
use wasmtime_wasi::p1::WasiP1Ctx;
use wasmtime_wasi::WasiCtxBuilder;

const PROTOCOL: u16 = 3;
const WASMTIME: &str = "51.0.2";
const ABI: i32 = 0;

/// Growth past a call's free floor is asked for in steps of this size.
const GROW_STEP: u64 = 4 * 1024 * 1024;
/// Table elements a store may hold, as `Runtime.Wasmex`'s store limits.
const MAX_TABLE_ELEMENTS: usize = 1_000_000;
const MAX_TABLES: u32 = 4;
/// Uploaded modules a serving port keeps loaded beside its pinned ones.
const MAX_UNPINNED: usize = 64;
/// An instance that grew past this is not kept: a large body's memory goes
/// back at once. A fresh Lua or JavaScript instance holds 1 to 1.5 MiB. Nor
/// is one that grew past half of what a call may take (`roomy`).
const MAX_KEPT_BYTES: u64 = 4 * 1024 * 1024;
/// An instance is replaced after this many calls, whatever it holds.
const MAX_KEPT_CALLS: u32 = 10_000;
/// How long a guest may take to reset (it takes some 10 to 30 µs).
const RESET_MS: u64 = 50;
/// A host call's operation name and argument, at most: a larger one is
/// refused in the guest (`argument_too_large`) before a byte of it is
/// copied out of guest memory (the node's `Frame.max_host_op_bytes/0`,
/// `Frame.max_host_arg_bytes/0`).
const MAX_HOST_OP_BYTES: usize = 64;
const MAX_HOST_ARG_BYTES: usize = 8 * 1024 * 1024;

const REQUIRED_EXPORTS: [&str; 5] = [
    "alternera_abi",
    "alternera_alloc",
    "alternera_run",
    "alternera_check",
    "memory",
];

// Outcomes of a call, the first byte of an `r` frame.
const OK: u8 = 0;
const TRAP: u8 = 1;
const TIMEOUT: u8 = 2;
const MEMORY_LIMIT: u8 = 3;
const NOT_LOADED: u8 = 4;

// Flags of a `C` frame.
const TAKES_INPUT: u8 = 1;
/// The export is followed by a 32-byte label: the instance may be kept for
/// the next call with the same one (`KEPT`).
const LABELLED: u8 = 2;

// Flags of an `L` frame.
const PINNED: u8 = 1;
/// The file was compiled without time checks (`clock`).
const UNCHECKED: u8 = 2;

/// The engine's settings. Everything that shapes compiled code is the same
/// in `serve` and `compile`, so a compiled file loads in every port.
struct Options {
    max_memory: u64,
    instances: u32,
    keep_resident: usize,
    /// Instances kept between calls (`KEPT`), beside `instances`.
    keep: u32,
    /// `compile` only: whether the module is given time checks (`clock`).
    time_checks: bool,
}

impl Options {
    fn parse(args: &[String]) -> Options {
        let mut o = Options {
            max_memory: 128 * 1024 * 1024,
            instances: 9,
            keep_resident: 2 * 1024 * 1024,
            keep: 4,
            time_checks: true,
        };
        let mut i = 0;
        while i < args.len() {
            let value = args.get(i + 1).and_then(|v| v.parse::<u64>().ok());
            match (args[i].as_str(), value) {
                ("--max-memory", Some(v)) => o.max_memory = v,
                ("--instances", Some(v)) => o.instances = v.max(1) as u32,
                ("--keep-resident", Some(v)) => o.keep_resident = v as usize,
                ("--keep", Some(v)) => o.keep = v.min(64) as u32,
                ("--time-checks", Some(v)) => o.time_checks = v != 0,
                (other, _) => fail(&format!("unknown or malformed option {other}")),
            }
            i += 2;
        }
        o
    }
}

fn engine(o: &Options, checked: bool) -> wasmtime::Result<Engine> {
    let mut pool = PoolingAllocationConfig::default();
    let instances = o.instances + o.keep;
    pool.total_core_instances(instances)
        .total_memories(instances)
        .total_tables(instances * MAX_TABLES)
        .total_gc_heaps(instances)
        .max_memories_per_module(1)
        .max_tables_per_module(MAX_TABLES)
        .table_elements(MAX_TABLE_ELEMENTS)
        .max_memory_size(o.max_memory as usize)
        .linear_memory_keep_resident(o.keep_resident)
        .max_unused_warm_slots(instances);

    let mut config = Config::new();
    config
        .cranelift_opt_level(OptLevel::Speed)
        .epoch_interruption(checked)
        // Faults come as signals, which reach `clock`'s handler too.
        .macos_use_mach_ports(false)
        .wasm_exceptions(true)
        .wasm_memory64(false)
        .memory_init_cow(true)
        .allocation_strategy(InstanceAllocationStrategy::Pooling(pool));
    Engine::new(&config)
}

// ── Frames ──────────────────────────────────────────────────────────────

struct Io {
    input: BufReader<io::Stdin>,
    output: BufWriter<io::Stdout>,
}

/// The pipe, in `serve` only. A host import reaches it from inside a
/// guest; the lock is held for one read or one write, never across a
/// nested call.
static IO: Mutex<Option<Io>> = Mutex::new(None);

fn serving() -> bool {
    IO.lock().unwrap().is_some()
}

fn read_frame() -> Vec<u8> {
    let mut guard = IO.lock().unwrap();
    let io = guard.as_mut().expect("the pipe");
    let mut len = [0u8; 4];
    if io.input.read_exact(&mut len).is_err() {
        // The node closed the port, or died: nothing more will come.
        exit(0);
    }
    let len = u32::from_be_bytes(len) as usize;
    let mut frame = vec![0u8; len];
    if io.input.read_exact(&mut frame).is_err() {
        exit(0);
    }
    frame
}

fn write_frame(parts: &[&[u8]]) {
    let mut guard = IO.lock().unwrap();
    let io = guard.as_mut().expect("the pipe");
    let len: usize = parts.iter().map(|p| p.len()).sum();
    let ok = io.output.write_all(&(len as u32).to_be_bytes()).is_ok()
        && parts.iter().all(|p| io.output.write_all(p).is_ok())
        && io.output.flush().is_ok();
    if !ok {
        exit(0);
    }
}

/// A frame that breaks the protocol ends the process: the node replaces
/// it, and nothing half-understood is acted on.
fn violation(what: &str) -> ! {
    eprintln!("alternera_wasm_host: protocol violation: {what}");
    exit(3)
}

fn fail(what: &str) -> ! {
    eprintln!("alternera_wasm_host: {what}");
    exit(2)
}

struct Cursor<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Cursor { bytes, at: 0 }
    }

    fn take(&mut self, n: usize) -> &'a [u8] {
        if self.at + n > self.bytes.len() {
            violation("a frame shorter than its fields");
        }
        let part = &self.bytes[self.at..self.at + n];
        self.at += n;
        part
    }

    fn u8(&mut self) -> u8 {
        self.take(1)[0]
    }

    fn u16(&mut self) -> u16 {
        u16::from_le_bytes(self.take(2).try_into().unwrap())
    }

    fn u32(&mut self) -> u32 {
        u32::from_le_bytes(self.take(4).try_into().unwrap())
    }

    fn u64(&mut self) -> u64 {
        u64::from_le_bytes(self.take(8).try_into().unwrap())
    }

    fn rest(&mut self) -> &'a [u8] {
        let part = &self.bytes[self.at..];
        self.at = self.bytes.len();
        part
    }
}

// ── The store ───────────────────────────────────────────────────────────

/// What one call's store holds: an empty WASI (no arguments, environment,
/// files or standard streams) and the call's limits.
struct Ctx {
    wasi: WasiP1Ctx,
    /// The module has time checks; if not, `clock` closes its memory.
    checked: bool,
    /// `clock` guards this store's memory.
    guarded: bool,
    /// The guest's time ran out while it was guarded.
    overran: bool,
    limit: u64,
    /// Memory the call may take without asking; past it each step is
    /// asked for with a `g` frame (`u64::MAX`: never ask).
    free: u64,
    granted: u64,
    deadline: Instant,
    cancelled: bool,
    claim_refused: bool,
    /// The guest is resetting after its call (`keep`): the node has the
    /// result and the port may be another call's, so nothing is asked of it.
    resetting: bool,
}

impl ResourceLimiter for Ctx {
    fn memory_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        let desired = desired as u64;
        if desired > self.limit {
            return Ok(false);
        }
        if desired > self.free && desired > self.granted && serving() {
            if self.resetting {
                return Ok(false);
            }
            let want = desired.div_ceil(GROW_STEP).saturating_mul(GROW_STEP).min(self.limit);
            write_frame(&[b"g", &want.to_le_bytes()]);
            match await_frame(b'G', false) {
                Some(frame) if frame.get(1) == Some(&1) => self.granted = want,
                Some(_) => {
                    self.claim_refused = true;
                    return Ok(false);
                }
                None => {
                    self.cancelled = true;
                    return Err(wasmtime::format_err!("the call was cancelled"));
                }
            }
        }
        if self.guarded {
            clock::growing(desired as usize);
        }
        Ok(true)
    }

    fn table_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        Ok(desired <= MAX_TABLE_ELEMENTS)
    }
}

struct Shared {
    engine: Engine,
    linker: Linker<Ctx>,
}

static OPTIONS: OnceLock<Options> = OnceLock::new();
/// One engine for modules without time checks and one for those with them:
/// the checks are a setting of the engine.
static SHARED: [OnceLock<Shared>; 2] = [const { OnceLock::new() }; 2];

fn shared(checked: bool) -> &'static Shared {
    SHARED[checked as usize].get().expect("the engine")
}

fn setup(o: Options) {
    let _ = OPTIONS.set(o);
    clock::start(|| {
        if let Some(shared) = SHARED[true as usize].get() {
            shared.engine.increment_epoch();
        }
    });
}

/// Makes the engine when its first module comes: a process that runs no
/// uploaded module reserves no memory for one. Only the serving thread asks.
fn ready(checked: bool) -> wasmtime::Result<&'static Shared> {
    let cell = &SHARED[checked as usize];
    if cell.get().is_none() {
        let engine = engine(OPTIONS.get().expect("the options"), checked)?;
        let mut linker: Linker<Ctx> = Linker::new(&engine);
        wasmtime_wasi::p1::add_to_linker_sync(&mut linker, |ctx: &mut Ctx| &mut ctx.wasi)?;
        linker.func_wrap("alternera", "host_call", host_call)?;
        linker.func_wrap("alternera", "body_read", body_read)?;
        let _ = cell.set(Shared { engine, linker });
    }
    Ok(shared(checked))
}

fn new_store(checked: bool, limit: u64, free: u64, timeout_ms: u64) -> Store<Ctx> {
    let ctx = Ctx {
        wasi: WasiCtxBuilder::new().build_p1(),
        checked,
        guarded: false,
        overran: false,
        limit,
        free,
        granted: 0,
        deadline: Instant::now() + Duration::from_millis(timeout_ms),
        cancelled: false,
        claim_refused: false,
        resetting: false,
    };
    let mut store = Store::new(&shared(checked).engine, ctx);
    store.limiter(|ctx| ctx);
    if !checked {
        return store;
    }
    // Each tick looks at the clock rather than counting ticks: a sleeping
    // ticker wakes late (on macOS a 2 ms sleep took about 3), so a count
    // of ticks ran half as long again as the time it stood for.
    store.set_epoch_deadline(1);
    store.epoch_deadline_callback(|ctx| {
        if Instant::now() >= ctx.data().deadline {
            Err(Trap::Interrupt.into())
        } else {
            Ok(UpdateDeadline::Continue(1))
        }
    });
    store
}

/// Runs the guest in `f` with something to end it at the store's deadline:
/// its own time checks, or `clock` closing its memory.
fn within_time<R>(
    store: &mut Store<Ctx>,
    instance: &wasmtime::Instance,
    f: impl FnOnce(&mut Store<Ctx>) -> R,
) -> R {
    let memory = instance.get_memory(&mut *store, "memory");
    let size = |store: &Store<Ctx>| memory.map(|m| m.data_size(store)).unwrap_or(0);
    let (base, len) = match memory {
        Some(memory) if !store.data().checked => {
            (memory.data_ptr(&*store) as usize, memory.data_size(&*store))
        }
        _ => (0, 0),
    };
    if store.data().checked {
        store.set_epoch_deadline(1);
    }
    clock::guard(base, len, store.data().deadline);
    store.data_mut().guarded = len > 0;
    let result = f(store);
    let overran = clock::unguard(size(store));
    let ctx = store.data_mut();
    ctx.guarded = false;
    ctx.overran = overran;
    result
}

// ── Host imports ────────────────────────────────────────────────────────

fn memory_of(caller: &mut Caller<'_, Ctx>) -> wasmtime::Result<wasmtime::Memory> {
    match caller.get_export("memory") {
        Some(Extern::Memory(memory)) => Ok(memory),
        _ => Err(wasmtime::format_err!("the module exports no memory")),
    }
}

fn read_guest(
    caller: &mut Caller<'_, Ctx>,
    memory: wasmtime::Memory,
    ptr: i32,
    len: i32,
) -> wasmtime::Result<Vec<u8>> {
    let mut bytes = vec![0u8; len.max(0) as usize];
    memory.read(&mut *caller, ptr as u32 as usize, &mut bytes)?;
    Ok(bytes)
}

/// `alternera.host_call`: the operation goes to the node, which serves it
/// in the process that made the call; the answer is written into a buffer
/// from the guest's own `alternera_alloc`. 0 is a refusal.
fn host_call(
    mut caller: Caller<'_, Ctx>,
    op_ptr: i32,
    op_len: i32,
    arg_ptr: i32,
    arg_len: i32,
) -> wasmtime::Result<i64> {
    if !serving() || caller.data().resetting || Instant::now() >= caller.data().deadline {
        return Ok(0);
    }
    let memory = memory_of(&mut caller)?;
    if let Some(refusal) = over_caps(op_len, arg_len) {
        return give(&mut caller, memory, &refusal);
    }
    let op = read_guest(&mut caller, memory, op_ptr, op_len)?;
    let arg = read_guest(&mut caller, memory, arg_ptr, arg_len)?;
    if caller.data().guarded {
        // A nested call opens this memory if it is closed: all there is, and
        // not what a growth that failed would have added.
        clock::resized(memory.data_size(&caller));
    }
    write_frame(&[b"c", &(op.len() as u32).to_le_bytes(), &op, &arg]);

    let reply = match await_frame(b'R', true) {
        Some(frame) => frame,
        None => {
            caller.data_mut().cancelled = true;
            return Err(wasmtime::format_err!("the call was cancelled"));
        }
    };
    if reply.get(1) != Some(&1) {
        return Ok(0);
    }
    give(&mut caller, memory, &reply[2..])
}

/// The answer to a host call over the caps, as the node words it
/// (`Frame.host_call_within_caps/2`): 1, then the error's type and message
/// as fields. None for a call within them.
fn over_caps(op_len: i32, arg_len: i32) -> Option<Vec<u8>> {
    let (op_len, arg_len) = (op_len.max(0) as usize, arg_len.max(0) as usize);
    let message = if op_len > MAX_HOST_OP_BYTES {
        format!("a host operation's name is at most {MAX_HOST_OP_BYTES} bytes, got {op_len}")
    } else if arg_len > MAX_HOST_ARG_BYTES {
        format!("a host call's argument is at most {MAX_HOST_ARG_BYTES} bytes, got {arg_len}")
    } else {
        return None;
    };
    let mut answer = vec![1u8];
    for field in [b"argument_too_large".as_slice(), message.as_bytes()] {
        answer.extend_from_slice(&(field.len() as u32).to_le_bytes());
        answer.extend_from_slice(field);
    }
    Some(answer)
}

/// Writes a host call's answer into a buffer from the guest's own
/// `alternera_alloc` and packs where it is; 0 when the guest had no room.
fn give(
    caller: &mut Caller<'_, Ctx>,
    memory: wasmtime::Memory,
    answer: &[u8],
) -> wasmtime::Result<i64> {
    let alloc = match caller.get_export("alternera_alloc") {
        Some(Extern::Func(f)) => f.typed::<i32, i32>(&*caller)?,
        _ => return Err(wasmtime::format_err!("the module exports no alternera_alloc")),
    };
    let ptr = alloc.call(&mut *caller, answer.len() as i32)?;
    if ptr == 0 {
        return Ok(0);
    }
    memory.write(&mut *caller, ptr as u32 as usize, answer)?;
    Ok(((ptr as u32 as i64) << 32) | answer.len() as i64)
}

/// `alternera.body_read`: a range of a body the step holds, asked of the
/// node and held to what fits in guest memory from `ptr`.
fn body_read(
    mut caller: Caller<'_, Ctx>,
    which: i32,
    offset: i64,
    ptr: i32,
    len: i32,
) -> wasmtime::Result<i32> {
    if !serving() || caller.data().resetting {
        return Ok(-1);
    }
    let memory = memory_of(&mut caller)?;
    let room = memory.data_size(&caller).saturating_sub(ptr.max(0) as usize);
    let len = (len.max(0) as usize).min(room) as u32;
    let which: u8 = if which == 1 { 1 } else { 0 };
    write_frame(&[b"b", &[which], &(offset.max(0) as u64).to_le_bytes(), &len.to_le_bytes()]);

    let reply = match await_frame(b'B', false) {
        Some(frame) => frame,
        None => {
            caller.data_mut().cancelled = true;
            return Err(wasmtime::format_err!("the call was cancelled"));
        }
    };
    if reply.get(1) != Some(&1) {
        return Ok(-1);
    }
    let bytes = &reply[2..];
    let bytes = &bytes[..bytes.len().min(len as usize)];
    memory.write(&mut caller, ptr.max(0) as usize, bytes)?;
    Ok(bytes.len() as i32)
}

/// Waits for the frame tagged `want`. Meanwhile, while a host call is
/// served (`nested`), the node may load modules and run nested calls on
/// this port. `None` is a cancel.
fn await_frame(want: u8, nested: bool) -> Option<Vec<u8>> {
    clock::waiting(true);
    let frame = answer_to(want, nested);
    clock::waiting(false);
    frame
}

fn answer_to(want: u8, nested: bool) -> Option<Vec<u8>> {
    loop {
        let frame = read_frame();
        match frame.first().copied() {
            Some(tag) if tag == want => return Some(frame),
            Some(b'X') => return None,
            Some(b'L') if nested => load(&frame),
            Some(b'U') if nested => unload(&frame),
            Some(b'C') if nested => call(&frame, true),
            Some(b'H') => hello(),
            Some(tag) => violation(&format!("frame {:?} while waiting for {:?}", tag as char, want as char)),
            None => violation("an empty frame"),
        }
    }
}

// ── Modules ─────────────────────────────────────────────────────────────

struct Loaded {
    pre: InstancePre<Ctx>,
    initialize: bool,
    pinned: bool,
    checked: bool,
    used: u64,
}

static MODULES: Mutex<Option<HashMap<[u8; 32], Loaded>>> = Mutex::new(None);
static USES: AtomicU64 = AtomicU64::new(0);

fn with_modules<R>(f: impl FnOnce(&mut HashMap<[u8; 32], Loaded>) -> R) -> R {
    let mut guard = MODULES.lock().unwrap();
    f(guard.get_or_insert_with(HashMap::new))
}

fn missing_exports(module: &Module) -> Vec<&'static str> {
    REQUIRED_EXPORTS
        .iter()
        .copied()
        .filter(|name| module.get_export(name).is_none())
        .collect()
}

/// `L`: a compiled module from the node's cache directory, which only the
/// node writes (a compiled file is loaded as native code, unchecked).
fn load(frame: &[u8]) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    let flags = c.u8();
    let (pinned, checked) = (flags & PINNED != 0, flags & UNCHECKED == 0);
    let path = String::from_utf8_lossy(c.rest()).into_owned();

    let loaded = ready(checked)
        .and_then(|shared| {
            let module = unsafe { Module::deserialize_file(&shared.engine, Path::new(&path)) }?;
            let missing = missing_exports(&module);
            if !missing.is_empty() {
                return Err(wasmtime::format_err!("the module does not export {}", missing.join(", ")));
            }
            let initialize = module.get_export("_initialize").is_some();
            let pre = shared.linker.instantiate_pre(&module)?;
            Ok((pre, initialize))
        });

    match loaded {
        Ok((pre, initialize)) => {
            with_modules(|modules| {
                let used = USES.fetch_add(1, Ordering::Relaxed);
                modules.insert(digest, Loaded { pre, initialize, pinned, checked, used });
                evict(modules);
            });
            write_frame(&[b"l", &[0, initialize as u8]]);
        }
        Err(error) => write_frame(&[b"l", &[1], format!("{error:?}").as_bytes()]),
    }
}

fn evict(modules: &mut HashMap<[u8; 32], Loaded>) {
    while modules.values().filter(|m| !m.pinned).count() > MAX_UNPINNED {
        let oldest = modules
            .iter()
            .filter(|(_, m)| !m.pinned)
            .min_by_key(|(_, m)| m.used)
            .map(|(d, _)| *d);
        match oldest {
            Some(digest) => {
                modules.remove(&digest);
            }
            None => break,
        }
    }
}

fn unload(frame: &[u8]) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    with_modules(|modules| modules.remove(&digest));
    with_kept(|kept| kept.retain(|k| k.digest != digest));
    write_frame(&[b"u"]);
}

fn hello() {
    let target = format!("{}-{}", std::env::consts::ARCH, std::env::consts::OS);
    write_frame(&[
        b"h",
        &PROTOCOL.to_le_bytes(),
        &[WASMTIME.len() as u8],
        WASMTIME.as_bytes(),
        target.as_bytes(),
    ]);
}

// ── A call ──────────────────────────────────────────────────────────────

struct Outcome {
    kind: u8,
    memory: u64,
    payload: Vec<u8>,
}

/// An instance kept after its call for the next one with its label.
struct Kept {
    digest: [u8; 32],
    label: [u8; 32],
    store: Store<Ctx>,
    instance: wasmtime::Instance,
    calls: u32,
}

/// The instances kept, the last used at the end. Only a call the node makes
/// outside another takes from it or adds to it: a nested call leaves it
/// alone, so what is kept never stands in the way of one.
static KEPT: Mutex<Vec<Kept>> = Mutex::new(Vec::new());
static KEEP: AtomicU64 = AtomicU64::new(0);

fn with_kept<R>(f: impl FnOnce(&mut Vec<Kept>) -> R) -> R {
    f(&mut KEPT.lock().unwrap())
}

fn memory_size(store: &mut Store<Ctx>, instance: &wasmtime::Instance) -> u64 {
    instance.get_memory(&mut *store, "memory").map(|m| m.data_size(&*store) as u64).unwrap_or(0)
}

/// Whether an instance leaves a call with this limit room enough. What an
/// earlier call freed is in pieces, so a script that fits its limit in a
/// fresh instance might not in one that has grown close to it.
fn roomy(memory: u64, limit: u64) -> bool {
    memory <= limit / 2
}

/// The instance kept under `label`, made ready for a call with these
/// limits. One that holds too much for them is dropped.
fn take_kept(
    digest: &[u8; 32],
    label: &[u8; 32],
    limit: u64,
    free: u64,
    timeout_ms: u64,
) -> Option<Kept> {
    let mut kept = with_kept(|all| {
        let at = all.iter().position(|k| k.label == *label && k.digest == *digest)?;
        Some(all.remove(at))
    })?;
    let memory = memory_size(&mut kept.store, &kept.instance);
    if memory > free || !roomy(memory, limit) {
        return None;
    }
    let ctx = kept.store.data_mut();
    ctx.limit = limit;
    ctx.free = free;
    ctx.granted = 0;
    ctx.cancelled = false;
    ctx.claim_refused = false;
    ctx.resetting = false;
    ctx.deadline = Instant::now() + Duration::from_millis(timeout_ms);
    Some(kept)
}

/// Keeps an instance whose call ended well, when its guest promises
/// (`alternera_reset`) that nothing of the call reaches the next. The node
/// has its answer by now and waits for nothing. Only a shipped (pinned)
/// module is asked: its reset runs outside the call's slot and time, which an
/// uploaded module's own code must not.
fn keep(mut kept: Kept) {
    let most = KEEP.load(Ordering::Relaxed) as usize;
    kept.calls += 1;
    let memory = memory_size(&mut kept.store, &kept.instance);
    if most == 0
        || kept.calls >= MAX_KEPT_CALLS
        || memory > MAX_KEPT_BYTES
        || !roomy(memory, kept.store.data().limit)
    {
        return;
    }
    let Ok(reset) = kept.instance.get_typed_func::<(), i32>(&mut kept.store, "alternera_reset") else {
        return;
    };
    let ctx = kept.store.data_mut();
    ctx.resetting = true;
    ctx.deadline = Instant::now() + Duration::from_millis(RESET_MS);
    let reset = within_time(&mut kept.store, &kept.instance, |store| reset.call(store, ()));
    if !matches!(reset, Ok(1)) {
        return;
    }
    with_kept(|all| {
        if all.len() >= most {
            all.remove(0);
        }
        all.push(kept);
    });
}

/// `C`: one export of a loaded module, in the instance kept under the
/// call's label or else a fresh one from the pool. The result is written
/// before the instance is reset or dropped, so the node already has its
/// answer meanwhile.
fn call(frame: &[u8], nested: bool) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    let flags = c.u8();
    let timeout_ms = c.u32() as u64;
    let limit = c.u64();
    let free = c.u64();
    let export_len = c.u16() as usize;
    let export = String::from_utf8_lossy(c.take(export_len)).into_owned();
    let label: Option<[u8; 32]> = (flags & LABELLED != 0).then(|| c.take(32).try_into().unwrap());
    let label = label.filter(|_| !nested);
    let input = c.rest();

    let found = with_modules(|modules| {
        modules.get_mut(&digest).map(|m| {
            m.used = USES.fetch_add(1, Ordering::Relaxed);
            (m.pre.clone(), m.initialize, m.pinned, m.checked)
        })
    });

    let label = label.filter(|_| matches!(found, Some((_, _, true, _))));
    let mut reused = false;
    let (outcome, store, instance, calls) = match found {
        None => (
            Outcome { kind: NOT_LOADED, memory: 0, payload: Vec::new() },
            None,
            None,
            0,
        ),
        Some((pre, initialize, _, checked)) => {
            match label.and_then(|label| take_kept(&digest, &label, limit, free, timeout_ms)) {
                Some(Kept { mut store, instance, calls, .. }) => {
                    reused = true;
                    let outcome = run_in(&mut store, &instance, false, &export, flags, input);
                    (outcome, Some(store), Some(instance), calls)
                }
                None => {
                    let mut store = new_store(checked, limit, free, timeout_ms);
                    let (outcome, instance) =
                        run(&mut store, &pre, initialize, &export, flags, input);
                    (outcome, Some(store), instance, 0)
                }
            }
        }
    };

    write_frame(&[
        b"r",
        &[outcome.kind, reused as u8],
        &outcome.memory.to_le_bytes(),
        &outcome.payload,
    ]);
    if let (Some(label), OK, Some(store), Some(instance)) = (label, outcome.kind, store, instance) {
        keep(Kept { digest, label, store, instance, calls });
    }
}

/// A call in a fresh instance, answered with it.
fn run(
    store: &mut Store<Ctx>,
    pre: &InstancePre<Ctx>,
    initialize: bool,
    export: &str,
    flags: u8,
    input: &[u8],
) -> (Outcome, Option<wasmtime::Instance>) {
    let instance = match pre.instantiate(&mut *store) {
        Ok(instance) => instance,
        Err(error) => {
            let text = format!("{error:?}");
            let kind = if memory_refusal(&text) || store.data().claim_refused {
                MEMORY_LIMIT
            } else {
                TRAP
            };
            let outcome = Outcome {
                kind,
                memory: 0,
                payload: format!("the module could not be instantiated: {text}").into_bytes(),
            };
            return (outcome, None);
        }
    };
    (run_in(store, &instance, initialize, export, flags, input), Some(instance))
}

fn run_in(
    store: &mut Store<Ctx>,
    instance: &wasmtime::Instance,
    initialize: bool,
    export: &str,
    flags: u8,
    input: &[u8],
) -> Outcome {
    let memory = instance.get_memory(&mut *store, "memory");
    let size = |store: &Store<Ctx>| memory.map(|m| m.data_size(store) as u64).unwrap_or(0);

    let result: wasmtime::Result<Vec<u8>> = within_time(store, instance, |store| {
        if initialize {
            instance
                .get_typed_func::<(), ()>(&mut *store, "_initialize")?
                .call(&mut *store, ())?;
        }
        if flags & TAKES_INPUT == 0 {
            let func = instance
                .get_func(&mut *store, export)
                .ok_or_else(|| wasmtime::format_err!("the module does not export {export}"))?;
            let mut results = vec![Val::I64(0); func.ty(&*store).results().len()];
            func.call(&mut *store, &[], &mut results)?;
            let value = match results.first() {
                Some(Val::I32(v)) => *v as i64,
                Some(Val::I64(v)) => *v,
                _ => 0,
            };
            return Ok(value.to_le_bytes().to_vec());
        }
        let memory = memory.ok_or_else(|| wasmtime::format_err!("the module exports no memory"))?;
        let alloc = instance.get_typed_func::<i32, i32>(&mut *store, "alternera_alloc")?;
        let ptr = alloc.call(&mut *store, input.len() as i32)?;
        if ptr == 0 {
            return Err(wasmtime::format_err!(AllocationRefused));
        }
        memory.write(&mut *store, ptr as u32 as usize, input)?;
        let func = instance.get_typed_func::<(i32, i32), i64>(&mut *store, export)?;
        let packed = func.call(&mut *store, (ptr, input.len() as i32))? as u64;
        let (ptr, len) = ((packed >> 32) as usize, (packed & 0xffff_ffff) as usize);
        if ptr == 0 {
            return Ok(Vec::new());
        }
        let mut reply = vec![0u8; len];
        memory.read(&*store, ptr, &mut reply)?;
        Ok(reply)
    });

    match result {
        Ok(reply) => Outcome { kind: OK, memory: size(store), payload: reply },
        Err(error) => {
            let memory_now = size(store);
            let interrupted = match error.downcast_ref::<Trap>() {
                Some(Trap::Interrupt) => true,
                // What reading closed memory comes to.
                Some(Trap::MemoryOutOfBounds) => store.data().overran,
                _ => false,
            };
            if store.data().cancelled || interrupted {
                return Outcome { kind: TIMEOUT, memory: memory_now, payload: Vec::new() };
            }
            if error.downcast_ref::<AllocationRefused>().is_some() || store.data().claim_refused {
                return Outcome { kind: MEMORY_LIMIT, memory: memory_now, payload: Vec::new() };
            }
            if refused_after_trap(store, instance) {
                return Outcome { kind: MEMORY_LIMIT, memory: memory_now, payload: Vec::new() };
            }
            let text = trap_text(&error);
            let kind = if memory_refusal(&text) { MEMORY_LIMIT } else { TRAP };
            Outcome { kind, memory: memory_now, payload: text.into_bytes() }
        }
    }
}

/// A trap's text as wasmex words it on its first line (`wasm trap: …`),
/// which the framework reads, then the whole error with its backtrace.
fn trap_text(error: &wasmtime::Error) -> String {
    match error.downcast_ref::<Trap>() {
        Some(trap) => format!("wasm trap: {trap}\n{error:?}"),
        None => format!("{error}\n{error:?}"),
    }
}

#[derive(Debug)]
struct AllocationRefused;

impl std::fmt::Display for AllocationRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the guest's allocator refused the input")
    }
}

impl std::error::Error for AllocationRefused {}

/// A guest whose language aborts on a refused allocation traps; it says so
/// through `alternera_allocation_refused`, asked after the trap within
/// what is left of the call's deadline (at most a second): the node kills
/// the process shortly past the deadline, so the question never outlives
/// it. Past the deadline it is not asked and the trap stands.
fn refused_after_trap(store: &mut Store<Ctx>, instance: &wasmtime::Instance) -> bool {
    let now = Instant::now();
    if now >= store.data().deadline {
        return false;
    }
    match instance.get_typed_func::<(), i32>(&mut *store, "alternera_allocation_refused") {
        Ok(func) => {
            let deadline = store.data().deadline.min(now + Duration::from_millis(1_000));
            store.data_mut().deadline = deadline;
            matches!(within_time(store, instance, |store| func.call(store, ())), Ok(1))
        }
        Err(_) => false,
    }
}

fn memory_refusal(text: &str) -> bool {
    text.contains("memory minimum size") || text.contains("exceeds memory limits")
        || text.contains("resource limiter")
}

// ── Modes ───────────────────────────────────────────────────────────────

fn serve(o: Options) {
    KEEP.store(o.keep as u64, Ordering::Relaxed);
    setup(o);
    if let Err(error) = ready(false) {
        fail(&format!("the engine could not be made: {error:?}"));
    }
    *IO.lock().unwrap() = Some(Io {
        input: BufReader::with_capacity(1 << 16, io::stdin()),
        output: BufWriter::with_capacity(1 << 16, io::stdout()),
    });
    loop {
        let frame = read_frame();
        match frame.first().copied() {
            Some(b'H') => hello(),
            Some(b'L') => load(&frame),
            Some(b'U') => unload(&frame),
            Some(b'C') => call(&frame, false),
            // A cancel that crossed its call's result.
            Some(b'X') => {}
            Some(tag) => violation(&format!("frame {:?} outside a call", tag as char)),
            None => violation("an empty frame"),
        }
    }
}

/// One line on stdout: `ok INIT ABI`, `missing NAMES` or `error TEXT`.
fn compile(input: &str, output: &str, o: Options) {
    let checked = o.time_checks;
    let probe_limit = o.max_memory.min(64 * 1024 * 1024);
    setup(o);
    let shared = ready(checked)
        .unwrap_or_else(|error| fail(&format!("the engine could not be made: {error:?}")));
    let wasm = std::fs::read(input).unwrap_or_else(|e| fail(&format!("cannot read {input}: {e}")));
    let module = match Module::new(&shared.engine, &wasm) {
        Ok(module) => module,
        Err(error) => return answer(&format!("error compile {}", one_line(&format!("{error:?}")))),
    };
    let missing = missing_exports(&module);
    if !missing.is_empty() {
        return answer(&format!("missing {}", missing.join(",")));
    }
    let pre = match shared.linker.instantiate_pre(&module) {
        Ok(pre) => pre,
        Err(error) => return answer(&format!("error link {}", one_line(&format!("{error:?}")))),
    };
    let initialize = module.get_export("_initialize").is_some();
    let mut store = new_store(checked, probe_limit, u64::MAX, 5_000);
    let (outcome, _) = run(&mut store, &pre, initialize, "alternera_abi", 0, &[]);
    drop(store);
    if outcome.kind != OK {
        let text = String::from_utf8_lossy(&outcome.payload).into_owned();
        return answer(&format!("error abi {} {}", outcome.kind, one_line(&text)));
    }
    let abi = i64::from_le_bytes(outcome.payload[..8].try_into().unwrap());

    let bytes = match module.serialize() {
        Ok(bytes) => bytes,
        Err(error) => return answer(&format!("error serialize {}", one_line(&format!("{error:?}")))),
    };
    let partial = format!("{output}.partial");
    if let Err(e) = std::fs::write(&partial, &bytes).and_then(|_| std::fs::rename(&partial, output)) {
        fail(&format!("cannot write {output}: {e}"));
    }
    answer(&format!("ok {} {}", initialize as u8, abi));
}

fn one_line(text: &str) -> String {
    text.replace('\n', " | ")
}

fn answer(line: &str) {
    println!("{line}");
}

/// No core file: this process's memory holds the bodies and the secret
/// values of the call it ran last. On Linux it also dies with its parent.
fn harden() {
    unsafe {
        let none = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        libc::setrlimit(libc::RLIMIT_CORE, &none);
        #[cfg(target_os = "linux")]
        {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
        }
    }
}

fn main() {
    harden();
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("serve") => {
            let o = Options::parse(&args[2..]);
            // Nested calls run on this thread's stack, one level per
            // `pipeline.call`: room for the runner's depth limit.
            let server = thread::Builder::new()
                .name("serve".into())
                .stack_size(64 * 1024 * 1024)
                .spawn(move || serve(o))
                .expect("the serving thread");
            let _ = server.join();
        }
        Some("compile") if args.len() >= 4 => {
            let o = Options::parse(&args[4..]);
            compile(&args[2], &args[3], o);
        }
        Some("version") => println!("alternera_wasm_host protocol {PROTOCOL} wasmtime {WASMTIME} abi {ABI}"),
        _ => fail("usage: alternera_wasm_host serve|compile IN OUT|version [--max-memory BYTES] [--instances N] [--keep-resident BYTES] [--keep N] [--time-checks 0|1]"),
    }
}
