/*
 * alternera_records.h: the guest side of a Stream step, which gets its
 * body's array a few elements at a time. Optional: a language without it
 * has no Stream mode. Nothing in it knows the language; include it after
 * alternera_guest.h, in the one C file that defines
 * ALTERNERA_GUEST_IMPLEMENTATION, and define the export
 *
 *   int64_t alternera_records(int32_t ptr, int32_t len)
 *
 * A batch. The body arrives in pieces, and the proxy makes one ordinary
 * call of this export for each: a batch. Nothing is held in the guest
 * between two batches, so each runs the script's setup again (its top
 * level, then its head function) before its own work, in an instance that
 * shows nothing of the batch before.
 *
 * The setup log. For the setup to end in the same state in every batch,
 * what it reads from outside is the same in every batch: the first one
 * logs the clock, the random bytes and the host's answers, and the others
 * read them back. So an id or a time the setup makes is one for the whole
 * body, and a store write in it happens once. The guest routes those reads
 * through alternera_setup_value and alternera_setup_host, starts the setup
 * with alternera_setup_begin and ends it with alternera_setup_end; outside
 * a setup they do nothing of their own.
 *
 * Frames (a field is a 32-bit little-endian length and that many bytes).
 *
 *   request: field source, field env, field log, field head (the keys
 *            before the array as a JSON object, or empty when the script
 *            does not ask for them), field tail (the keys after it, in the
 *            tail phase), field stats (JSON, in the tail phase), u8 phase,
 *            u8 started (an element was read before this text), u8 replay
 *            (log is one to read back; else record it), then the text: the
 *            array's, from where the last batch left it.
 *   reply:   status ALTERNERA_BATCH, flags, then a = the output, b = the log
 *            when this batch recorded it, c = three u32: the bytes of the
 *            text that were read, the elements, and the ones the script
 *            left out; outputs empty. Or any other status of
 *            alternera_guest.h, when the script failed.
 *
 *   The phases: ALTERNERA_PHASE_HEAD answers what head returned, as JSON
 *   (empty for nothing); ALTERNERA_PHASE_EACH reads every whole element of
 *   the text and answers what each returned for them, as JSON with a comma
 *   between two; ALTERNERA_PHASE_TAIL answers what tail returned, as HEAD;
 *   ALTERNERA_PHASE_TAIL_ALONE is TAIL for a script without a head: the keys
 *   in the head field are tail's, and the setup runs no head.
 */
#ifndef ALTERNERA_RECORDS_H
#define ALTERNERA_RECORDS_H

#include "alternera_guest.h"

#define ALTERNERA_BATCH 7

/* A batch reply's flags: the array's end was read; the text is no JSON
 * array; an element of it is no JSON. */
#define ALTERNERA_ARRAY_CLOSED 1
#define ALTERNERA_NOT_AN_ARRAY 2
#define ALTERNERA_NOT_AN_ELEMENT 4

#define ALTERNERA_PHASE_HEAD 0
#define ALTERNERA_PHASE_EACH 1
#define ALTERNERA_PHASE_TAIL 2
#define ALTERNERA_PHASE_TAIL_ALONE 3

/* The most a setup log holds: it goes along with every batch. The proxy
 * holds the log, the env and the keys before the array together to the
 * same. */
#define ALTERNERA_SETUP_LOG_MAX (1024 * 1024)

typedef struct {
  alternera_bytes source, env, log, head, tail, stats, text;
  int phase;
  int started;
  int replay;
} alternera_records_request;

/* Splits a request frame. 0 when it is well formed. */
static int alternera_parse_records(const char *ptr, size_t len, alternera_records_request *out);

/* The reply frame of a batch. `log` is added when this batch recorded it. */
static int64_t alternera_batch_reply(int flags, alternera_bytes output, size_t read,
                                     uint32_t records, uint32_t left_out);

/*
 * The next whole element of an array's text, from *at (after the `[`, or
 * after the comma behind the element before): ALTERNERA_ELEMENT with its
 * text in *element and *at moved past the comma or `]` behind it,
 * ALTERNERA_ARRAY_END for the `]` of an array with no further element,
 * ALTERNERA_CUT when the text ends before that (*at stays), or
 * ALTERNERA_BAD_ARRAY. *closed is set once the `]` is read. Only strings
 * and nesting are judged here: the decoder judges the element.
 */
#define ALTERNERA_CUT 0
#define ALTERNERA_ELEMENT 1
#define ALTERNERA_ARRAY_END 2
#define ALTERNERA_BAD_ARRAY (-1)
static int alternera_next_element(const char **at, const char *end, int started,
                                  alternera_bytes *element, int *closed);

/* Starts the setup: what it reads from outside goes through the log. */
static void alternera_setup_begin(const alternera_records_request *request);

/* Ends it: 0, or why its state cannot be had again in the next batch. */
#define ALTERNERA_SETUP_TOO_LARGE 1
#define ALTERNERA_SETUP_DIVERGED 2
static int alternera_setup_end(void);

/* Whether the setup's values come from the log, so there is none to read. */
static int alternera_setup_replaying(void);

/* A value the setup read from outside (the clock, random bytes): logged,
 * or replaced by the logged one. */
static void alternera_setup_value(void *value, size_t len);

/* alternera_host through the log. */
static int alternera_setup_host(const char *op, size_t op_len, const char *arg, size_t arg_len,
                                alternera_bytes *answer, alternera_bytes *type,
                                alternera_bytes *message);

/* Frees what the last batch logged: before the next call in the instance. */
static void alternera_records_free(void);

#include <stdlib.h>
#include <string.h>

static int alternera_take_field(const char **at, size_t *left, alternera_bytes *out) {
  if (*left < 4) return -1;
  uint32_t len = alternera_u32(*at);
  if ((size_t)len > *left - 4) return -1;
  out->ptr = *at + 4;
  out->len = len;
  *at += 4 + (size_t)len;
  *left -= 4 + (size_t)len;
  return 0;
}

static int alternera_parse_records(const char *ptr, size_t len, alternera_records_request *out) {
  alternera_bytes *fields[] = {&out->source, &out->env,  &out->log,
                               &out->head,   &out->tail, &out->stats};
  for (size_t i = 0; i < sizeof fields / sizeof *fields; i++)
    if (alternera_take_field(&ptr, &len, fields[i])) return -1;
  if (len < 3) return -1;
  out->phase = ptr[0];
  out->started = ptr[1];
  out->replay = ptr[2];
  out->text.ptr = ptr + 3;
  out->text.len = len - 3;
  return 0;
}

static int alternera_next_element(const char **at, const char *end, int started,
                                  alternera_bytes *element, int *closed) {
  const char *p = *at;
  while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
  if (p == end) return ALTERNERA_CUT;
  if (*p == ']') {
    if (started) return ALTERNERA_BAD_ARRAY; /* a comma with nothing after it */
    *at = p + 1;
    *closed = 1;
    return ALTERNERA_ARRAY_END;
  }
  if (*p == ',') return ALTERNERA_BAD_ARRAY;
  const char *from = p;
  int depth = 0;
  for (; p < end; p++) {
    switch (*p) {
      case '"':
        for (p++; p < end && *p != '"'; p++)
          if (*p == '\\') p++;
        if (p >= end) return ALTERNERA_CUT;
        break;
      case '{':
      case '[':
        depth++;
        break;
      case '}':
        if (depth-- == 0) return ALTERNERA_BAD_ARRAY;
        break;
      case ']':
        if (depth-- > 0) break;
        *closed = 1;
        goto whole;
      case ',':
        if (depth == 0) goto whole;
    }
  }
  return ALTERNERA_CUT;
whole:
  element->ptr = from;
  element->len = (size_t)(p - from);
  *at = p + 1;
  return ALTERNERA_ELEMENT;
}

/* ---- The setup log ------------------------------------------------------
 * An entry is a kind, a hash of what was asked and the answer's length,
 * then the answer. The hash tells a setup that did not run the same way
 * again (one that asks by a table's address, say) from one that did. */
#define ALTERNERA_LOG_VALUE 'v'
#define ALTERNERA_LOG_ANSWER 'a'
#define ALTERNERA_LOG_FAILURE 'f'
#define ALTERNERA_LOG_ENTRY 9

static struct {
  int running, replay, problem;
  char *log; /* what this batch recorded */
  size_t len, cap;
  const char *at; /* what is left of the one it was given */
  size_t left;
} alternera_setup;

static void alternera_records_free(void) {
  alternera_mem_free(alternera_setup.log);
  memset(&alternera_setup, 0, sizeof alternera_setup);
}

static void alternera_setup_begin(const alternera_records_request *request) {
  alternera_records_free();
  alternera_setup.running = 1;
  alternera_setup.replay = request->replay;
  alternera_setup.at = request->log.ptr;
  alternera_setup.left = request->log.len;
}

static int alternera_setup_end(void) {
  if (alternera_setup.running && alternera_setup.replay && alternera_setup.left > 0)
    alternera_setup.problem = ALTERNERA_SETUP_DIVERGED;
  alternera_setup.running = 0;
  return alternera_setup.problem;
}

static int alternera_setup_replaying(void) {
  return alternera_setup.running && alternera_setup.replay;
}

static uint32_t alternera_hash(uint32_t hash, const char *bytes, size_t len) {
  for (size_t i = 0; i < len; i++) hash = (hash ^ (unsigned char)bytes[i]) * 16777619u;
  return hash;
}

/* Room for `len` more bytes of log, or NULL. */
static char *alternera_log_room(size_t len) {
  if (len > ALTERNERA_SETUP_LOG_MAX - alternera_setup.len) {
    alternera_setup.problem = ALTERNERA_SETUP_TOO_LARGE;
    return NULL;
  }
  size_t need = alternera_setup.len + len;
  if (need > alternera_setup.cap) {
    size_t cap = alternera_setup.cap ? alternera_setup.cap * 2 : 256;
    while (cap < need) cap *= 2;
    char *grown = alternera_mem_realloc(alternera_setup.log, cap);
    if (!grown) return NULL;
    alternera_setup.log = grown;
    alternera_setup.cap = cap;
  }
  char *at = alternera_setup.log + alternera_setup.len;
  alternera_setup.len = need;
  return at;
}

static char *alternera_log_entry(int kind, uint32_t hash, size_t len) {
  char *at = alternera_log_room(ALTERNERA_LOG_ENTRY + len);
  if (!at) return NULL;
  uint32_t n = (uint32_t)len;
  at[0] = (char)kind;
  memcpy(at + 1, &hash, 4);
  memcpy(at + 5, &n, 4);
  return at + ALTERNERA_LOG_ENTRY;
}

/* The log's next entry when it answers what is asked now; 0 when not. */
static int alternera_log_next(uint32_t hash, int *kind, alternera_bytes *answer) {
  uint32_t asked, len;
  if (alternera_setup.left >= ALTERNERA_LOG_ENTRY) {
    memcpy(&asked, alternera_setup.at + 1, 4);
    memcpy(&len, alternera_setup.at + 5, 4);
    if (asked == hash && len <= alternera_setup.left - ALTERNERA_LOG_ENTRY) {
      *kind = alternera_setup.at[0];
      answer->ptr = alternera_setup.at + ALTERNERA_LOG_ENTRY;
      answer->len = len;
      alternera_setup.at += ALTERNERA_LOG_ENTRY + (size_t)len;
      alternera_setup.left -= ALTERNERA_LOG_ENTRY + (size_t)len;
      return 1;
    }
  }
  alternera_setup.problem = ALTERNERA_SETUP_DIVERGED;
  return 0;
}

static void alternera_setup_value(void *value, size_t len) {
  if (!alternera_setup.running) return;
  if (!alternera_setup.replay) {
    char *at = alternera_log_entry(ALTERNERA_LOG_VALUE, (uint32_t)len, len);
    if (at) memcpy(at, value, len);
    return;
  }
  int kind;
  alternera_bytes logged;
  if (alternera_log_next((uint32_t)len, &kind, &logged) && logged.len == len)
    memcpy(value, logged.ptr, len);
  else
    memset(value, 0, len);
}

static int alternera_setup_host(const char *op, size_t op_len, const char *arg, size_t arg_len,
                                alternera_bytes *answer, alternera_bytes *type,
                                alternera_bytes *message) {
  if (!alternera_setup.running)
    return alternera_host(op, op_len, arg, arg_len, answer, type, message);

  uint32_t hash = alternera_hash(alternera_hash(2166136261u, op, op_len), arg, arg_len);
  if (alternera_setup.replay) {
    int kind;
    alternera_bytes logged;
    if (!alternera_log_next(hash, &kind, &logged)) {
      *type = alternera_str("script_error");
      *message = alternera_str("the script's setup did not run the same way for each batch");
      return ALTERNERA_HOST_FAILED;
    }
    if (kind == ALTERNERA_LOG_ANSWER) {
      *answer = logged;
      return ALTERNERA_HOST_OK;
    }
    *type = *message = alternera_none;
    if (!alternera_take_field(&logged.ptr, &logged.len, type)) *message = logged;
    return ALTERNERA_HOST_FAILED;
  }

  int status = alternera_host(op, op_len, arg, arg_len, answer, type, message);
  if (status == ALTERNERA_HOST_OK) {
    char *at = alternera_log_entry(ALTERNERA_LOG_ANSWER, hash, answer->len);
    if (at && answer->len) memcpy(at, answer->ptr, answer->len);
  } else if (status == ALTERNERA_HOST_FAILED) {
    char *at = alternera_log_entry(ALTERNERA_LOG_FAILURE, hash, 4 + type->len + message->len);
    if (at) {
      at = alternera_put_field(at, *type);
      if (message->len) memcpy(at, message->ptr, message->len);
    }
  }
  return status;
}

static int64_t alternera_batch_reply(int flags, alternera_bytes output, size_t read,
                                     uint32_t records, uint32_t left_out) {
  uint32_t counts[3] = {(uint32_t)read, records, left_out};
  alternera_bytes log = {alternera_setup.log, alternera_setup.len};
  alternera_bytes c = {(const char *)counts, sizeof counts};
  return alternera_reply(ALTERNERA_BATCH, flags, output, log, c, alternera_none);
}

#endif /* ALTERNERA_RECORDS_H */
