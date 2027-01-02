/*
 * The framework's test guest: not an interpreter, but a module on
 * alternera_guest.h whose "source" picks one fixed behaviour, so the
 * framework's own tests can exercise the runtime, the frames and the host
 * calls without a real language. Built by build.sh beside it into
 * ../fixtures/test_guest.wasm.
 *
 * The source is a command and its argument, separated by one space:
 *
 *   return TEXT        returns TEXT as a string
 *   json JSON          returns JSON as a value
 *   typed TYPE TEXT    returns TEXT with content type TYPE
 *   nothing            returns nothing
 *   env                returns the env JSON as a string
 *   body WHICH         returns the whole body WHICH (request or response),
 *                      read through body_read in 7-byte pieces
 *   host OP ARG        calls host operation OP with ARG; returns its JSON
 *                      answer as a value, or fails with its error
 *   hostcatch OP ARG   the same, returning "caught" on an error
 *   hostloop N         calls "log" N times, returns nothing
 *   outputs JSON       returns nothing and sets the outputs object JSON
 *   fail TYPE STATUS MESSAGE   fail(TYPE, MESSAGE, STATUS); STATUS - for none
 *   error LINE MESSAGE a script error on LINE
 *   invalid MESSAGE    an unusable result
 *   loop               runs forever
 *   spin               runs forever without touching its memory
 *   copy               copies 4 MiB forever, in the runtime's native code
 *   growloop           grows by 8 MiB, then runs forever in the new memory
 *   take               grows by 48 MiB and reads the request body into it
 *                      in one piece
 *   grow               allocates 1 MiB at a time until refused, then
 *                      returns "survived", as a script that catches it
 *   trap               traps
 *   global             returns "fresh" and sets a global; returns "reused"
 *                      when the global was already set
 *   keep WHAT          returns what the last reset came to ("none" before
 *                      any) and lets the instance be kept, doing WHAT in
 *                      the reset: nothing, host (a host call), body (a body
 *                      read) or grow (8 MiB); every other command's
 *                      instance goes
 *
 * alternera_records, a batch of a streamed array, knows three sources,
 * each of which makes the host call "log" in its setup:
 *
 *   each ...           answers every element as it came, the keys before the
 *                      array as head's and "stats" with the counts as tail's
 *   eachspin ...       runs forever at the first element
 *   eachtrap ...       traps at the first element
 *
 * alternera_check reports a line that starts with "!" as a syntax error.
 */
#define ALTERNERA_GUEST_IMPLEMENTATION
#include "../../c_src/alternera_guest.h"
#include "../../c_src/alternera_records.h"

#include <stdlib.h>
#include <string.h>

static int global_set = 0;
static volatile unsigned ticks = 0;
static char keep_what = 0; /* the first letter of keep's WHAT */
static const char *reset_came_to = "none";

static int starts(alternera_bytes text, const char *word, alternera_bytes *rest) {
  size_t n = strlen(word);
  if (text.len < n || memcmp(text.ptr, word, n) != 0) return 0;
  if (text.len > n && text.ptr[n] != ' ') return 0;
  rest->ptr = text.ptr + (text.len > n ? n + 1 : n);
  rest->len = text.len > n ? text.len - n - 1 : 0;
  return 1;
}

/* The next word of *text, which moves past it and one space. */
static alternera_bytes word(alternera_bytes *text) {
  size_t i = 0;
  while (i < text->len && text->ptr[i] != ' ') i++;
  alternera_bytes w = {text->ptr, i};
  size_t skip = i < text->len ? i + 1 : i;
  text->ptr += skip;
  text->len -= skip;
  return w;
}

static int64_t returned(alternera_bytes value, int flags, alternera_bytes type) {
  return alternera_reply(ALTERNERA_RETURNED, flags, value, type, alternera_none, alternera_none);
}

static int64_t nothing(alternera_bytes outputs) {
  return alternera_reply(ALTERNERA_NOTHING, 0, alternera_none, alternera_none, alternera_none,
                         outputs);
}

static int64_t read_body(alternera_bytes which_name) {
  int which = which_name.len == 8 && memcmp(which_name.ptr, "response", 8) == 0
                  ? ALTERNERA_RESPONSE_BODY
                  : ALTERNERA_REQUEST_BODY;
  size_t cap = 64, len = 0;
  char *buffer = alternera_mem_alloc(cap);
  if (!buffer) return nothing(alternera_none);
  for (;;) {
    if (len + 7 > cap) {
      cap *= 2;
      char *grown = alternera_mem_realloc(buffer, cap);
      if (!grown) return nothing(alternera_none);
      buffer = grown;
    }
    int32_t got = alternera_body_read(which, (int64_t)len, buffer + len, 7);
    if (got < 0) {
      return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("no such body"),
                             alternera_str("1"), alternera_none, alternera_none);
    }
    if (got == 0) break;
    len += (size_t)got;
  }
  alternera_bytes body = {buffer, len};
  return returned(body, 0, alternera_none);
}

static int64_t host(alternera_bytes rest, int catch_error) {
  alternera_bytes op = word(&rest);
  alternera_bytes answer, type, message;
  switch (alternera_host(op.ptr, op.len, rest.ptr, rest.len, &answer, &type, &message)) {
    case ALTERNERA_HOST_OK:
      return returned(answer, ALTERNERA_VALUE_JSON, alternera_none);
    case ALTERNERA_HOST_FAILED:
      if (catch_error) return returned(alternera_str("caught"), 0, alternera_none);
      return alternera_reply(ALTERNERA_HOST_ERROR, 0, type, message, alternera_none,
                             alternera_none);
    default:
      return nothing(alternera_none);
  }
}

/* Almost all its time is spent outside compiled code. */
__attribute__((target("bulk-memory"))) static void copy(void) {
  size_t half = 4 * 1024 * 1024;
  size_t page = __builtin_wasm_memory_grow(0, 2 * half / 65536);
  if (page == (size_t)-1) return;
  char *at = (char *)(page * 65536);
  volatile unsigned long copies = 0;
  for (;;) {
    copies++; /* as an interpreter reads its memory between two copies */
    __asm__ volatile(
        "local.get %0\nlocal.get %1\nlocal.get %2\nmemory.copy 0, 0"
        : : "r"(at), "r"(at + half), "r"(half) : "memory");
  }
}

static void grow_and_loop(void) {
  size_t page = __builtin_wasm_memory_grow(0, 128);
  if (page == (size_t)-1) return;
  volatile char *at = (char *)(page * 65536);
  for (size_t i = 0;; i = (i + 4096) % (8 * 1024 * 1024)) at[i]++;
}

static int64_t take(void) {
  const int32_t room = 48 * 1024 * 1024;
  size_t page = __builtin_wasm_memory_grow(0, room / 65536);
  if (page != (size_t)-1)
    alternera_body_read(ALTERNERA_REQUEST_BODY, 0, (char *)(page * 65536), room);
  return returned(alternera_str("taken"), 0, alternera_none);
}

static int64_t grow(void) {
  /* Held on purpose: a script that keeps what it allocated. */
  void *held = NULL;
  for (;;) {
    void **chunk = alternera_mem_alloc(1024 * 1024);
    if (!chunk) break;
    *chunk = held;
    held = chunk;
  }
  return returned(alternera_str("survived"), 0, alternera_none);
}

ALTERNERA_EXPORT("alternera_run") int64_t alternera_run(int32_t ptr, int32_t len) {
  alternera_request request;
  if (alternera_parse_request((const char *)(uintptr_t)ptr, (size_t)len, &request) != 0) {
    return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("bad request frame"),
                           alternera_none, alternera_none, alternera_none);
  }
  alternera_bytes source = request.source, rest;
  keep_what = 0;

  if (starts(source, "return", &rest)) return returned(rest, 0, alternera_none);
  if (starts(source, "json", &rest)) return returned(rest, ALTERNERA_VALUE_JSON, alternera_none);
  if (starts(source, "typed", &rest)) {
    alternera_bytes type = word(&rest);
    return returned(rest, ALTERNERA_HAS_CONTENT_TYPE, type);
  }
  if (starts(source, "nothing", &rest)) return nothing(alternera_none);
  if (starts(source, "env", &rest)) return returned(request.env, 0, alternera_none);
  if (starts(source, "body", &rest)) return read_body(rest);
  if (starts(source, "hostcatch", &rest)) return host(rest, 1);
  if (starts(source, "hostloop", &rest)) {
    long n = strtol(rest.ptr, NULL, 10);
    alternera_bytes answer, type, message;
    for (long i = 0; i < n; i++) {
      alternera_host("log", 3, "\"tick\"", 6, &answer, &type, &message);
    }
    return nothing(alternera_none);
  }
  if (starts(source, "host", &rest)) return host(rest, 0);
  if (starts(source, "outputs", &rest)) return nothing(rest);
  if (starts(source, "fail", &rest)) {
    alternera_bytes type = word(&rest);
    alternera_bytes status = word(&rest);
    if (status.len == 1 && status.ptr[0] == '-') status = alternera_none;
    return alternera_reply(ALTERNERA_FAILED, 0, type, rest, status, alternera_none);
  }
  if (starts(source, "error", &rest)) {
    alternera_bytes line = word(&rest);
    return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, rest, line, alternera_none,
                           alternera_none);
  }
  if (starts(source, "invalid", &rest)) {
    return alternera_reply(ALTERNERA_INVALID_RESULT, 0, rest, alternera_none, alternera_none,
                           alternera_none);
  }
  if (starts(source, "loop", &rest)) {
    volatile unsigned long spins = 0;
    for (;;) spins++;
  }
  if (starts(source, "spin", &rest)) {
    for (;;) __asm__ volatile("");
  }
  if (starts(source, "copy", &rest)) copy();
  if (starts(source, "growloop", &rest)) grow_and_loop();
  if (starts(source, "take", &rest)) return take();
  if (starts(source, "grow", &rest)) return grow();
  if (starts(source, "trap", &rest)) __builtin_trap();
  if (starts(source, "global", &rest)) {
    int was = global_set;
    global_set = 1;
    return returned(alternera_str(was ? "reused" : "fresh"), 0, alternera_none);
  }
  if (starts(source, "keep", &rest)) {
    keep_what = rest.len ? rest.ptr[0] : 'n';
    return returned(alternera_str(reset_came_to), 0, alternera_none);
  }
  return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("unknown command"),
                         alternera_str("1"), alternera_none, alternera_none);
}

ALTERNERA_EXPORT("alternera_reset") int32_t alternera_reset(void) {
  alternera_bytes answer, type, message;
  char byte;
  int done = 0;
  switch (keep_what) {
    case 0:
      return 0;
    case 'h':
      done = alternera_host("tenant.secret", 13, "[]", 2, &answer, &type, &message) !=
             ALTERNERA_HOST_REFUSED;
      alternera_refused_flag = 0; /* or the next call ends as out of memory */
      break;
    case 'b':
      done = alternera_body_read(ALTERNERA_REQUEST_BODY, 0, &byte, 1) >= 0;
      break;
    case 'g':
      /* Not through alternera_mem_alloc, whose refusal ends the next call. */
      done = __builtin_wasm_memory_grow(0, 128) != (size_t)-1;
      break;
  }
  reset_came_to = done ? "done" : "refused";
  return 1;
}

ALTERNERA_EXPORT("alternera_records") int64_t alternera_records(int32_t ptr, int32_t len) {
  alternera_records_request request;
  alternera_bytes rest, answer, type, message;
  if (alternera_parse_records((const char *)(uintptr_t)ptr, (size_t)len, &request)) return 0;
  int spins = starts(request.source, "eachspin", &rest);
  int traps = starts(request.source, "eachtrap", &rest);

  alternera_setup_begin(&request);
  int status = alternera_setup_host("log", 3, "[\"setup\"]", 9, &answer, &type, &message);
  int ended = alternera_setup_end();
  if (status != ALTERNERA_HOST_OK || ended)
    return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str("the setup failed"),
                           alternera_none, alternera_none, alternera_none);

  if (request.phase == ALTERNERA_PHASE_HEAD)
    return alternera_batch_reply(0, request.head, 0, 0, 0);
  if (request.phase == ALTERNERA_PHASE_TAIL)
    return alternera_batch_reply(0, request.stats, 0, 0, 0);

  const char *at = request.text.ptr, *end = at + request.text.len;
  char *out = alternera_mem_alloc(request.text.len + 1);
  size_t n = 0;
  uint32_t records = 0;
  int started = request.started, closed = 0, flags = 0;
  for (;;) {
    alternera_bytes element;
    int got = alternera_next_element(&at, end, started, &element, &closed);
    if (got == ALTERNERA_BAD_ARRAY) flags |= ALTERNERA_NOT_AN_ARRAY;
    if (got != ALTERNERA_ELEMENT) break;
    while (spins) ticks++;
    if (traps) __builtin_trap();
    started = 1;
    if (n) out[n++] = ',';
    memcpy(out + n, element.ptr, element.len);
    n += element.len;
    records++;
    if (closed) break;
  }
  if (closed) flags |= ALTERNERA_ARRAY_CLOSED;
  alternera_bytes output = {out, n};
  return alternera_batch_reply(flags, output, (size_t)(at - request.text.ptr), records, 0);
}

ALTERNERA_EXPORT("alternera_check") int64_t alternera_check(int32_t ptr, int32_t len) {
  const char *source = (const char *)(uintptr_t)ptr;
  static const char none[] = "[]";
  int line = 1;
  for (int32_t i = 0; i < len; i++) {
    if ((i == 0 || source[i - 1] == '\n') && source[i] == '!') {
      char *json = alternera_mem_alloc(64);
      if (!json) return 0;
      int n = 0;
      const char *head = "[{\"line\":";
      memcpy(json, head, strlen(head));
      n += (int)strlen(head);
      char digits[12];
      int d = 0, value = line;
      do {
        digits[d++] = (char)('0' + value % 10);
        value /= 10;
      } while (value);
      while (d) json[n++] = digits[--d];
      const char *tail = ",\"message\":\"unexpected !\"}]";
      memcpy(json + n, tail, strlen(tail));
      n += (int)strlen(tail);
      return alternera_pack(json, (size_t)n);
    }
    if (source[i] == '\n') line++;
  }
  return alternera_pack(none, sizeof(none) - 1);
}
