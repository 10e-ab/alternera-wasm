/*
 * The Lua 5.4 step's guest: Lua 5.4.7, with lua-written-names.patch beside
 * this file (the names a table is written with), on the framework's guest
 * interface, version 0 (alternera_guest.h). Built by build.sh beside it into
 * ../priv/lua54.wasm.
 *
 * A call runs in a fresh instance, or in one `alternera_reset` put back
 * after its last call, so nothing one call leaves reaches the next. The state, its libraries and the API prelude (prelude.lua) are
 * set up once, in `alternera_preinit`, and the module's memory is
 * snapshotted after it (`wasmtime wizer`), so a call starts from a ready state; only
 * math.random's seed is set again per call (`alt_begin`). A save's check
 * compiles the source in a bare state, with no library and no prelude.
 *
 * The script is a Lua chunk, loaded under the name "=script" so Lua's own
 * positions read "script:N:"; the message handler (`msgh`) turns them, and
 * the errors raised here, into Script's form, "line N: ...".
 *
 * What this file adds to Lua, beside the glue:
 *   - an allocator on the guest interface's memory limit (`l_alloc`);
 *   - the JSON codec, which records an object's key order in a shared
 *     metatable (its "shape") so json.encode writes the keys as they came;
 *   - written tables, `{ name = value }`, which keep their names' order and
 *     those without a value (`alternera_written`);
 *   - `obj` and `arr`, and `pairs` in a fixed order (Luerl's), so a script
 *     that walks a table gives the same output on every call;
 *   - host calls, the held bodies, the clock, UUIDs and time.add.
 * The JSON codec, the shapes, `pairs` and the error handler come from the
 * Script plugin's parked native Lua engine (claude/script-native-lua-engine,
 * c_src/alternera_lua.c), where they were held to Script's conformance list.
 */
#define ALTERNERA_GUEST_IMPLEMENTATION
#include "alternera_guest.h"
#include "alternera_records.h"

#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"
#include "lapi.h"
#include "lgc.h"
#include "lstate.h"
#include "lstring.h"
#include "ltable.h"

static const char alt_prelude[] = {
#embed "prelude.lua"
};

/* A body is read from the host in pieces of this size. */
#define ALT_BODY_PIECE (64 * 1024)

static lua_State *alt_L;

/* ===================================================================== */
/* Memory                                                                 */
/* ===================================================================== */

/* Lua's allocator. A refused request makes Lua collect garbage and ask
 * again; the same request refused twice is the limit, noted on the guest
 * interface (alternera_note_refused), so the call ends as memory_limit
 * whatever a pcall in the script does with the error. A request the
 * collection made room for goes on as if nothing happened. Lua does not
 * ask again where it cannot collect (growing a stack), so any refusal is
 * also remembered (`alt_any_refused`), for `__refused` to settle a memory
 * error that reached the end of the script. */
static void *alt_refused_ptr = NULL;
static size_t alt_refused_size = 0;
static int alt_any_refused = 0;

static void *l_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
  (void)ud;
  (void)osize;
  if (nsize == 0) {
    free(ptr);
    return NULL;
  }
  void *np = realloc(ptr, nsize);
  if (!np) {
    alt_any_refused = 1;
    if (alt_refused_ptr == ptr && alt_refused_size == nsize) alternera_note_refused();
    alt_refused_ptr = ptr;
    alt_refused_size = nsize;
    return NULL;
  }
  alt_refused_ptr = NULL;
  alt_refused_size = 0;
  return np;
}

/* __refused(): whether the call's "not enough memory" error was a refused
 * allocation, noted as the limit when it was. Lua raises a script's own
 * error("not enough memory") as a memory error too, so the message alone
 * does not tell; a call in which nothing was refused did not run out. */
static int l_refused(lua_State *L) {
  if (alt_any_refused) alternera_note_refused();
  lua_pushboolean(L, alt_any_refused);
  return 1;
}

static int l_panic(lua_State *L) {
  (void)L;
  __builtin_trap();
}

/* ===================================================================== */
/* A growing buffer on Lua's allocator's memory                           */
/* ===================================================================== */

typedef struct {
  char *p;
  size_t n, cap;
  int failed;
} buf_t;

static void buf_reserve(buf_t *b, size_t extra) {
  if (b->failed || b->n + extra <= b->cap) return;
  size_t cap = b->cap ? b->cap : 256;
  while (cap < b->n + extra) cap *= 2;
  char *p = alternera_mem_realloc(b->p, cap);
  if (!p) {
    b->failed = 1;
    return;
  }
  b->p = p;
  b->cap = cap;
}

static void buf_add(buf_t *b, const void *s, size_t n) {
  buf_reserve(b, n);
  if (b->failed) return;
  memcpy(b->p + b->n, s, n);
  b->n += n;
}

static void buf_byte(buf_t *b, int c) {
  buf_reserve(b, 1);
  if (b->failed) return;
  b->p[b->n++] = (char)c;
}

static void buf_free(buf_t *b) {
  alternera_mem_free(b->p);
  b->p = NULL;
  b->n = b->cap = 0;
}

/* ===================================================================== */
/* Numbers as Erlang writes them, for JSON                                */
/* ===================================================================== */

/* The shortest digits that read back as `n`, and the decimal exponent of
 * the first: n = 0.D1D2... * 10^place. */
static int shortest_digits(double n, char *digits, int *place) {
  char tmp[40];
  for (int prec = 1; prec <= 17; prec++) {
    snprintf(tmp, sizeof tmp, "%.*e", prec - 1, n);
    if (strtod(tmp, NULL) == n || prec == 17) {
      int nd = 0;
      char *e = strchr(tmp, 'e');
      for (char *c = tmp; c < e; c++)
        if (*c >= '0' && *c <= '9') digits[nd++] = *c;
      while (nd > 1 && digits[nd - 1] == '0') nd--;
      digits[nd] = '\0';
      *place = atoi(e + 1) + 1;
      return nd;
    }
  }
  return 0;
}

static const char zeros[] =
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "00000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000";

/* float_to_binary(n, [short]): the shortest digits, written plainly or with
 * an exponent, whichever is shorter (plainly on a tie), always with a ".0"
 * or digits after the point: what Script's JSON writes for a float. */
static int alternera_number2str(char *s, size_t sz, double n) {
  if (isnan(n)) return snprintf(s, sz, "%s", signbit(n) ? "-nan" : "nan");
  if (isinf(n)) return snprintf(s, sz, "%s", n < 0 ? "-inf" : "inf");
  if (n == 0) return snprintf(s, sz, "%s", signbit(n) ? "-0.0" : "0.0");
  char digits[24];
  const char *sign = n < 0 ? "-" : "";
  int place, nd = shortest_digits(fabs(n), digits, &place);
  int exp = place - 1;
  char efmt[64];
  if (nd == 1)
    snprintf(efmt, sizeof efmt, "%c.0e%d", digits[0], exp);
  else
    snprintf(efmt, sizeof efmt, "%c.%se%d", digits[0], digits + 1, exp);
  char pfmt[400];
  if (place <= 0) {
    if (-place > 300) return snprintf(s, sz, "%s%s", sign, efmt);
    snprintf(pfmt, sizeof pfmt, "0.%.*s%s", -place, zeros, digits);
  } else if (place >= nd) {
    if (place > 300) return snprintf(s, sz, "%s%s", sign, efmt);
    snprintf(pfmt, sizeof pfmt, "%s%.*s.0", digits, place - nd, zeros);
  } else {
    snprintf(pfmt, sizeof pfmt, "%.*s.%s", place, digits, digits + place);
  }
  /* Erlang writes nothing of 2^53 or more plainly: past it a float is not
   * every integer, and the plain digits would claim a precision it lacks. */
  const char *pick = fabs(n) < 9007199254740992.0 && strlen(pfmt) <= strlen(efmt) ? pfmt : efmt;
  return snprintf(s, sz, "%s%s", sign, pick);
}

/* ===================================================================== */
/* The state's own values, kept in the registry                          */
/* ===================================================================== */

#define K_NULL "alternera.null"
#define K_OMIT "alternera.omit"
#define K_OBJECT "alternera.object"
#define K_ARRAY "alternera.array"
#define K_SHAPES "alternera.shapes"
#define K_TYPED "alternera.typed"
#define K_ENCODED "alternera.encoded"
#define K_API "alternera.api"
#define K_RANDOMSEED "alternera.randomseed"
#define MAX_SHAPES 4096
#define MAX_DEPTH 512

static int shapes_count = 0;

static void push_reg(lua_State *L, const char *key) { lua_getfield(L, LUA_REGISTRYINDEX, key); }

static int is_reg(lua_State *L, int idx, const char *key) {
  idx = lua_absindex(L, idx);
  push_reg(L, key);
  int same = lua_rawequal(L, idx, -1);
  lua_pop(L, 1);
  return same;
}

/* The line of the innermost frame of the script's own chunk, or 0. */
static int script_line(lua_State *L) {
  lua_Debug ar;
  for (int level = 0; lua_getstack(L, level, &ar); level++) {
    lua_getinfo(L, "Sl", &ar);
    if (ar.currentline > 0 && strcmp(ar.source, "=script") == 0) return ar.currentline;
  }
  return 0;
}

/* Raises `message` as Script's errors read: "line N: message". */
static int script_raise(lua_State *L, const char *fmt, ...) {
  char msg[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof msg, fmt, ap);
  va_end(ap);
  int line = script_line(L);
  if (line > 0)
    lua_pushfstring(L, "line %d: %s", line, msg);
  else
    lua_pushstring(L, msg);
  return lua_error(L);
}

/* The metatable of an object whose keys are the strings in the table at
 * `keys` (an array), shared by every object of the same keys in the same
 * order. Pushes it. */
static void push_shape(lua_State *L, int keys) {
  keys = lua_absindex(L, keys);
  lua_Integer n = (lua_Integer)lua_rawlen(L, keys);
  luaL_Buffer id;
  luaL_buffinit(L, &id);
  for (lua_Integer i = 1; i <= n; i++) {
    lua_rawgeti(L, keys, i);
    size_t len;
    const char *k = lua_tolstring(L, -1, &len);
    char head[4] = {(char)(len >> 24), (char)(len >> 16), (char)(len >> 8), (char)len};
    lua_pop(L, 1); /* the key stays alive in `keys` */
    luaL_addlstring(&id, head, 4);
    luaL_addlstring(&id, k, len);
  }
  luaL_pushresult(&id);
  push_reg(L, K_SHAPES);
  lua_pushvalue(L, -2);
  if (lua_rawget(L, -2) != LUA_TNIL) {
    lua_replace(L, -3);
    lua_pop(L, 1);
    return;
  }
  lua_pop(L, 1);
  lua_createtable(L, 0, 2);
  lua_pushliteral(L, "json.object");
  lua_setfield(L, -2, "__name");
  lua_pushvalue(L, keys);
  lua_setfield(L, -2, "__keys");
  if (shapes_count < MAX_SHAPES) {
    shapes_count++;
    lua_pushvalue(L, -3);
    lua_pushvalue(L, -2);
    lua_rawset(L, -4);
  }
  lua_replace(L, -3);
  lua_pop(L, 1);
}

/* 1 for an object's metatable (the marker or a shape), 2 for an array's,
 * 0 for none or another. */
static int marked(lua_State *L, int idx) {
  if (!lua_getmetatable(L, idx)) return 0;
  int kind = 0;
  push_reg(L, K_ARRAY);
  if (lua_rawequal(L, -1, -2))
    kind = 2;
  else {
    lua_pop(L, 1);
    push_reg(L, K_OBJECT);
    if (lua_rawequal(L, -1, -2))
      kind = 1;
    else if (lua_getfield(L, -2, "__keys") == LUA_TTABLE)
      kind = 1;
    lua_pop(L, 1);
  }
  lua_pop(L, 2);
  return kind;
}

/* ===================================================================== */
/* Key order: Luerl's, the array part ascending, then every other key in */
/* Erlang term order (numbers, booleans, tables and functions, strings). */
/* ===================================================================== */

typedef struct {
  int rank;
  double num;
  lua_Integer inum;
  int isint;
  const char *s;
  size_t len;
  int ref; /* index into the keys table */
} keyinfo;

static int key_rank(lua_State *L, int idx, keyinfo *k) {
  int t = lua_type(L, idx);
  k->s = NULL;
  k->len = 0;
  if (t == LUA_TNUMBER) {
    k->isint = lua_isinteger(L, idx);
    k->inum = k->isint ? lua_tointeger(L, idx) : 0;
    k->num = lua_tonumber(L, idx);
    return (k->isint && k->inum >= 1) ? 0 : 1;
  }
  if (t == LUA_TBOOLEAN) {
    k->num = lua_toboolean(L, idx);
    return 2;
  }
  if (t == LUA_TSTRING) {
    k->s = lua_tolstring(L, idx, &k->len);
    return 4;
  }
  return 3;
}

static int key_cmp(const void *a, const void *b) {
  const keyinfo *x = a, *y = b;
  if (x->rank != y->rank) return x->rank - y->rank;
  switch (x->rank) {
    case 0:
      return x->inum < y->inum ? -1 : x->inum > y->inum;
    case 1:
    case 2:
      return x->num < y->num ? -1 : x->num > y->num;
    case 4: {
      size_t m = x->len < y->len ? x->len : y->len;
      int c = memcmp(x->s, y->s, m);
      if (c) return c;
      return x->len < y->len ? -1 : x->len > y->len;
    }
    default:
      return x->ref - y->ref;
  }
}

/* ===================================================================== */
/* Written tables: `{ name = value, ... }`                                */
/* ===================================================================== */

/* A table made by a constructor whose fields all have constant, distinct
 * names keeps those names, in written order, where Lua keeps its metatable:
 * in the table itself (`written`, lua-written-names.patch), so a script sees
 * nothing of it and any metatable goes beside it. The names are one table
 * for the constructor, [i] = name and [name] = i; for a table merge made,
 * its shape's `__keys`, which has no [name] = i. A bit set in the table says
 * which names had no value there: each is JSON's null while it has none. A
 * name omit_blank left out is one without a value that is not in that set, as
 * a name removed later is. The set is `wnulls` for the first WRITTEN_BITS
 * names and the bytes of `wmore`, made for the first null past them. */
#define WRITTEN_BITS 32

int alternera_written_tables = 0; /* set once the prelude is compiled */
static const Table *alt_omit;     /* what omit_blank makes of a blank value */

static unsigned names_count(const Table *names) { return names->alimit; }

static TString *name_at(const Table *names, unsigned i) { return tsvalue(&names->array[i]); }

/* Pushes a value read from a table with Lua's own functions. */
static void push_value(lua_State *L, const TValue *value) {
  setobj2s(L, L->top.p, value);
  api_incr_top(L);
}

/* Whether name `i` was written without a value. */
static int wrote_null(const Table *t, unsigned i) {
  if (i < WRITTEN_BITS) return t->wnulls >> i & 1;
  i -= WRITTEN_BITS;
  return t->wmore && (getstr(t->wmore)[i / 8] >> (i % 8) & 1);
}

static void note_null(lua_State *L, Table *t, unsigned i) {
  if (i < WRITTEN_BITS) {
    t->wnulls |= (l_uint32)1 << i;
    return;
  }
  i -= WRITTEN_BITS;
  if (!t->wmore) {
    /* Not a value a script can reach, so its length need not make it short. */
    size_t bytes = (names_count(t->written) - WRITTEN_BITS + 7) / 8;
    TString *more = luaS_createlngstrobj(L, bytes);
    memset(getstr(more), 0, bytes);
    t->wmore = more;
    luaC_objbarrier(L, t, more);
  }
  getstr(t->wmore)[i / 8] |= (char)(1 << (i % 8));
}

static void set_names(lua_State *L, Table *t, Table *names) {
  t->written = names;
  luaC_objbarrier(L, t, names);
}

/* Whether name `i` is JSON's null now: written without a value, and given
 * none since. */
static int null_now(Table *t, unsigned i) {
  return wrote_null(t, i) && isempty(luaH_getstr(t, name_at(t->written, i)));
}

static int any_null_now(Table *t) {
  if (!t->written) return 0;
  if (!t->wnulls && !t->wmore) return 0;
  unsigned n = names_count(t->written);
  for (unsigned i = 0; i < n; i++)
    if (null_now(t, i)) return 1;
  return 0;
}

/* The end of such a constructor (OP_WRITTEN): `t` has its values. */
void alternera_written(lua_State *L, Table *t, Table *names) {
  unsigned n = names_count(names);
  set_names(L, t, names);
  for (unsigned i = 0; i < n; i++) {
    TValue *value = (TValue *)luaH_getstr(t, name_at(names, i));
    if (isempty(value)) note_null(L, t, i);
    else if (ttistable(value) && hvalue(value) == alt_omit) setempty(value);
  }
}

/* Pushes an array of the keys of the table at `idx` in that order, leaving
 * out the strings `skip` (a set table, or 0) holds. */
static void push_sorted_keys(lua_State *L, int idx, int skip) {
  idx = lua_absindex(L, idx);
  if (skip) skip = lua_absindex(L, skip);
  lua_newtable(L);
  int keys = lua_gettop(L);
  int n = 0;
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    lua_pop(L, 1);
    if (skip && lua_type(L, -1) == LUA_TSTRING) {
      lua_pushvalue(L, -1);
      int seen = lua_rawget(L, skip) != LUA_TNIL;
      lua_pop(L, 1);
      if (seen) continue;
    }
    lua_pushvalue(L, -1);
    lua_rawseti(L, keys, ++n);
  }
  if (n < 2) return;
  /* The sort's scratch is Lua memory, so it counts and is collected. */
  keyinfo *info = lua_newuserdatauv(L, sizeof(keyinfo) * (size_t)n, 0);
  for (int i = 0; i < n; i++) {
    lua_rawgeti(L, keys, i + 1);
    info[i].rank = key_rank(L, -1, &info[i]);
    info[i].ref = i + 1;
    lua_pop(L, 1); /* strings stay alive in `keys` */
  }
  qsort(info, (size_t)n, sizeof(keyinfo), key_cmp);
  lua_createtable(L, n, 0);
  for (int i = 0; i < n; i++) {
    lua_rawgeti(L, keys, info[i].ref);
    lua_rawseti(L, -2, i + 1);
  }
  lua_replace(L, keys);
  lua_pop(L, 1); /* the scratch */
}

/* pairs(t): __pairs, as in Lua; otherwise every key in Luerl's order. */
static int pairs_step(lua_State *L) {
  lua_Integer i = lua_tointeger(L, lua_upvalueindex(2));
  for (;;) {
    i++;
    if (lua_rawgeti(L, lua_upvalueindex(1), i) == LUA_TNIL) return 0;
    lua_pushvalue(L, -1);
    if (lua_rawget(L, 1) != LUA_TNIL) {
      lua_pushinteger(L, i);
      lua_replace(L, lua_upvalueindex(2));
      return 2;
    }
    lua_pop(L, 2);
  }
}

static int l_pairs(lua_State *L) {
  luaL_checkany(L, 1);
  if (luaL_getmetafield(L, 1, "__pairs") != LUA_TNIL) {
    lua_pushvalue(L, 1);
    lua_call(L, 1, 3);
    return 3;
  }
  luaL_checktype(L, 1, LUA_TTABLE);
  push_sorted_keys(L, 1, 0);
  lua_pushinteger(L, 0);
  lua_pushcclosure(L, pairs_step, 2);
  lua_pushvalue(L, 1);
  lua_pushnil(L);
  return 3;
}

/* ===================================================================== */
/* JSON text                                                              */
/* ===================================================================== */

static void enc_string(buf_t *b, const char *s, size_t n) {
  static const char hex[] = "0123456789abcdef";
  buf_byte(b, '"');
  size_t start = 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c >= 0x20 && c != '"' && c != '\\') continue;
    buf_add(b, s + start, i - start);
    start = i + 1;
    switch (c) {
      case '"': buf_add(b, "\\\"", 2); break;
      case '\\': buf_add(b, "\\\\", 2); break;
      case '\b': buf_add(b, "\\b", 2); break;
      case '\f': buf_add(b, "\\f", 2); break;
      case '\n': buf_add(b, "\\n", 2); break;
      case '\r': buf_add(b, "\\r", 2); break;
      case '\t': buf_add(b, "\\t", 2); break;
      default: {
        char u[6] = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]};
        buf_add(b, u, 6);
      }
    }
  }
  buf_add(b, s + start, n - start);
  buf_byte(b, '"');
}

/* Whether `s` is UTF-8 that JSON can carry. */
static int valid_utf8(const unsigned char *s, size_t n) {
  size_t i = 0;
  while (i < n) {
    unsigned char c = s[i];
    if (c < 0x80) {
      i++;
      continue;
    }
    int len;
    uint32_t cp;
    if ((c & 0xE0) == 0xC0) len = 2, cp = c & 0x1F;
    else if ((c & 0xF0) == 0xE0) len = 3, cp = c & 0x0F;
    else if ((c & 0xF8) == 0xF0) len = 4, cp = c & 0x07;
    else return 0;
    if (i + (size_t)len > n) return 0;
    for (int k = 1; k < len; k++) {
      if ((s[i + k] & 0xC0) != 0x80) return 0;
      cp = (cp << 6) | (s[i + k] & 0x3F);
    }
    if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000) ||
        cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
      return 0;
    i += (size_t)len;
  }
  return 1;
}

/* `s` as a JSON string, each byte that is not part of valid UTF-8
 * replaced by U+FFFD: for text the guest did not make, such as the
 * parser's message, which quotes the script's own bytes. */
static void enc_text(buf_t *b, const char *s, size_t n) {
  buf_t clean = {0};
  size_t i = 0;
  while (i < n) {
    size_t len = 1;
    unsigned char c = (unsigned char)s[i];
    if ((c & 0xE0) == 0xC0) len = 2;
    else if ((c & 0xF0) == 0xE0) len = 3;
    else if ((c & 0xF8) == 0xF0) len = 4;
    if (i + len <= n && valid_utf8((const unsigned char *)s + i, len)) {
      buf_add(&clean, s + i, len);
      i += len;
    } else {
      buf_add(&clean, "\xEF\xBF\xBD", 3);
      i++;
    }
  }
  if (clean.failed) b->failed = 1;
  enc_string(b, clean.p ? clean.p : "", clean.n);
  buf_free(&clean);
}

static int number_text(lua_State *L, int idx, char *tmp, size_t size) {
  if (lua_isinteger(L, idx))
    return snprintf(tmp, size, LUA_INTEGER_FMT, (LUAI_UACINT)lua_tointeger(L, idx));
  return alternera_number2str(tmp, size, lua_tonumber(L, idx));
}

/* Writing a Lua value as JSON text: an array is a table marked as one whose
 * keys are all 1..n, or an unmarked one whose keys are exactly 1..n; an
 * object writes its recorded keys first, then the others in Luerl's
 * order. A written table is an object while it has a name that is null.
 *
 * `omit` is what json.encode's options leave out (OMIT_*). An entry is
 * written first and taken back when it turns out to be one of those
 * (`dropped`), so an object or array that only held such entries is empty
 * by the time its own parent asks: the innermost goes first. `last` says
 * what `walk` just wrote. The value itself is never left out.
 *
 * NOT_GIVEN is for a table of inputs, outputs or options: a name written
 * there without a value is one not given, and only in the tables inside it
 * a null. */
enum { OMIT_NULL_KEYS = 1, OMIT_NULL_ELEMENTS = 2, OMIT_EMPTY = 4, NOT_GIVEN = 8 };
enum { WROTE_VALUE, WROTE_NULL, WROTE_EMPTY };

typedef struct {
  lua_State *L;
  buf_t *b;
  int omit;
  int last;
  char err[256];
} walk_t;

/* Takes back what was written since `mark` when it is a null or an empty
 * object or array that `omit` leaves out; whether it did. `nulls` is the
 * flag for a null in this place, a key's value or an element. */
static int dropped(walk_t *w, size_t mark, int nulls) {
  int drop = w->last == WROTE_NULL    ? w->omit & nulls
             : w->last == WROTE_EMPTY ? w->omit & OMIT_EMPTY
                                      : 0;
  if (drop) w->b->n = mark;
  return drop != 0;
}

static int walk(walk_t *w, int idx, int depth);

static int key_text(walk_t *w, const char *s, size_t n) {
  if (!valid_utf8((const unsigned char *)s, n)) {
    snprintf(w->err, sizeof w->err, "a key is not valid UTF-8");
    return -1;
  }
  enc_string(w->b, s, n);
  return 0;
}

static int walk_key(walk_t *w, int idx) {
  lua_State *L = w->L;
  int t = lua_type(L, idx);
  char tmp[64];
  const char *s;
  size_t n;
  if (t == LUA_TSTRING) {
    s = lua_tolstring(L, idx, &n);
  } else if (t == LUA_TNUMBER) {
    n = (size_t)number_text(L, idx, tmp, sizeof tmp);
    s = tmp;
  } else {
    const char *kind = t == LUA_TBOOLEAN ? "boolean" : t == LUA_TTABLE ? "table" : "function";
    snprintf(w->err, sizeof w->err, "a table key of type %s cannot be a JSON object key", kind);
    return -1;
  }
  return key_text(w, s, n);
}

/* Writes the entry whose value is on the top of the stack, popped, its key
 * the name `s`; `*first` is whether nothing of the object is written yet. */
static int walk_named(walk_t *w, const char *s, size_t n, int depth, int *first) {
  size_t mark = w->b->n;
  if (!*first) buf_byte(w->b, ',');
  if (key_text(w, s, n)) return -1;
  buf_byte(w->b, ':');
  if (walk(w, -1, depth + 1)) return -1;
  lua_pop(w->L, 1);
  if (!dropped(w, mark, OMIT_NULL_KEYS)) *first = 0;
  return 0;
}

/* Pushes the names in the array at `names` as a set. */
static void push_name_set(lua_State *L, int names) {
  lua_newtable(L);
  lua_Integer n = (lua_Integer)lua_rawlen(L, names);
  for (lua_Integer i = 1; i <= n; i++) {
    lua_rawgeti(L, names, i);
    lua_pushboolean(L, 1);
    lua_rawset(L, -3);
  }
}

static int walk_table(walk_t *w, int idx, int depth) {
  lua_State *L = w->L;
  idx = lua_absindex(L, idx);
  if (is_reg(L, idx, K_NULL)) {
    buf_add(w->b, "null", 4);
    w->last = WROTE_NULL;
    return 0;
  }
  if (is_reg(L, idx, K_OMIT)) {
    snprintf(w->err, sizeof w->err,
             "omit_blank(...) leaves a value out of obj(...), arr(...) or { name = ... } only; "
             "elsewhere test it with blank(v)");
    return -1;
  }
  if (depth > MAX_DEPTH) {
    snprintf(w->err, sizeof w->err, "nesting deeper than %d levels (a table that contains itself?)",
             MAX_DEPTH);
    return -1;
  }
  luaL_checkstack(L, 8, "nesting");
  Table *t = (Table *)lua_topointer(L, idx);
  int kind = any_null_now(t) ? 1 : marked(L, idx);
  /* Count the keys and see whether they are 1..n. */
  lua_Integer count = 0, max = 0;
  int all_index = 1;
  lua_pushnil(L);
  while (lua_next(L, idx)) {
    lua_pop(L, 1);
    count++;
    if (lua_isinteger(L, -1) && lua_tointeger(L, -1) >= 1) {
      lua_Integer k = lua_tointeger(L, -1);
      if (k > max) max = k;
    } else
      all_index = 0;
  }
  int array;
  if (kind == 2) array = all_index;
  else if (kind == 1) array = 0;
  else array = count > 0 && all_index && max == count;

  int first = 1;
  if (array) {
    buf_byte(w->b, '[');
    for (lua_Integer i = 1; i <= max; i++) {
      size_t mark = w->b->n;
      if (!first) buf_byte(w->b, ',');
      lua_rawgeti(L, idx, i); /* nil, a hole, is written as null */
      if (walk(w, -1, depth + 1)) return -1;
      lua_pop(L, 1);
      if (!dropped(w, mark, OMIT_NULL_ELEMENTS)) first = 0;
    }
    buf_byte(w->b, ']');
    w->last = first ? WROTE_EMPTY : WROTE_VALUE;
    return 0;
  }

  /* An object: its recorded keys that are still there, then the rest. */
  buf_byte(w->b, '{');
  int top = lua_gettop(L);
  lua_Integer written = 0;
  int skip = 0; /* the recorded keys as a set */
  if (t->written) {
    Table *names = t->written;
    unsigned n = names_count(names);
    int given_only = depth == 0 && (w->omit & NOT_GIVEN);
    for (unsigned i = 0; i < n; i++) {
      TString *name = name_at(names, i);
      const TValue *value = luaH_getstr(t, name);
      if (!isempty(value)) {
        push_value(L, value);
        written++;
      } else if (!given_only && wrote_null(t, i)) {
        lua_pushnil(L);
      } else
        continue;
      if (walk_named(w, getstr(name), tsslen(name), depth, &first)) return -1;
    }
    if (written < count) {
      TValue set;
      sethvalue(L, &set, names);
      push_value(L, &set);
      if (isdummy(names)) push_name_set(L, lua_gettop(L));
      skip = lua_gettop(L);
    }
  } else if (kind == 1 && lua_getmetatable(L, idx)) {
    if (lua_getfield(L, -1, "__keys") == LUA_TTABLE) {
      int order = lua_gettop(L);
      lua_Integer n = (lua_Integer)lua_rawlen(L, order);
      for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, order, i);
        lua_pushvalue(L, -1);
        if (lua_rawget(L, idx) != LUA_TNIL) {
          size_t len;
          const char *name = lua_tolstring(L, -2, &len);
          if (walk_named(w, name, len, depth, &first)) return -1;
          written++;
          lua_pop(L, 1);
        } else
          lua_pop(L, 2);
      }
      if (written < count) {
        push_name_set(L, order);
        skip = lua_gettop(L);
      }
    }
  }
  if (written < count) {
    push_sorted_keys(L, idx, skip);
    int keys = lua_gettop(L);
    lua_Integer n = (lua_Integer)lua_rawlen(L, keys);
    for (lua_Integer i = 1; i <= n; i++) {
      lua_rawgeti(L, keys, i);
      lua_pushvalue(L, -1);
      lua_rawget(L, idx);
      size_t mark = w->b->n;
      if (!first) buf_byte(w->b, ',');
      if (walk_key(w, -2)) return -1;
      buf_byte(w->b, ':');
      if (walk(w, -1, depth + 1)) return -1;
      lua_pop(L, 2);
      if (!dropped(w, mark, OMIT_NULL_KEYS)) first = 0;
    }
  }
  lua_settop(L, top);
  buf_byte(w->b, '}');
  w->last = first ? WROTE_EMPTY : WROTE_VALUE;
  return 0;
}

static int walk(walk_t *w, int idx, int depth) {
  lua_State *L = w->L;
  w->last = WROTE_VALUE;
  switch (lua_type(L, idx)) {
    case LUA_TNIL:
      buf_add(w->b, "null", 4);
      w->last = WROTE_NULL;
      return 0;
    case LUA_TBOOLEAN:
      if (lua_toboolean(L, idx)) buf_add(w->b, "true", 4);
      else buf_add(w->b, "false", 5);
      return 0;
    case LUA_TNUMBER: {
      double d = lua_tonumber(L, idx);
      if (!lua_isinteger(L, idx) && !isfinite(d)) {
        snprintf(w->err, sizeof w->err, "%s cannot be written as JSON",
                 isnan(d) ? "NaN" : "infinity");
        return -1;
      }
      char tmp[64];
      int n = number_text(L, idx, tmp, sizeof tmp);
      buf_add(w->b, tmp, (size_t)n);
      return 0;
    }
    case LUA_TSTRING: {
      size_t n;
      const char *s = lua_tolstring(L, idx, &n);
      if (!valid_utf8((const unsigned char *)s, n)) {
        snprintf(w->err, sizeof w->err, "a string is not valid UTF-8");
        return -1;
      }
      enc_string(w->b, s, n);
      return 0;
    }
    case LUA_TTABLE:
      /* A read-only view (the prelude's `steps`) is written as the table it
       * shows, which its metatable holds under `__readonly`. */
      if (lua_getmetatable(L, idx)) {
        lua_pushliteral(L, "__readonly");
        if (lua_rawget(L, -2) == LUA_TTABLE) {
          lua_remove(L, -2);
          if (walk_table(w, -1, depth)) return -1;
          lua_pop(L, 1);
          return 0;
        }
        lua_pop(L, 2);
      }
      return walk_table(w, idx, depth);
    case LUA_TFUNCTION:
      snprintf(w->err, sizeof w->err, "a function cannot be written as JSON");
      return -1;
    default:
      snprintf(w->err, sizeof w->err, "userdata cannot be written as JSON");
      return -1;
  }
}

/* The value at `idx` as JSON text without what `omit` (OMIT_*) leaves out,
 * pushed; 0, or -1 with the reason pushed. The text is built outside Lua's
 * heap and copied in once. */
static int to_json(lua_State *L, int idx, int omit) {
  idx = lua_absindex(L, idx);
  buf_t b = {0};
  walk_t w = {.L = L, .b = &b, .omit = omit};
  int top = lua_gettop(L);
  int status = walk(&w, idx, 0);
  lua_settop(L, top);
  if (b.failed) {
    buf_free(&b);
    lua_pushliteral(L, "not enough memory");
    return lua_error(L);
  }
  if (status) {
    buf_free(&b);
    lua_pushstring(L, w.err);
    return -1;
  }
  lua_pushlstring(L, b.p ? b.p : "", b.n);
  buf_free(&b);
  return 0;
}

/* ===================================================================== */
/* JSON decode, straight into tables                                      */
/* ===================================================================== */

typedef struct {
  lua_State *L;
  const unsigned char *p, *start, *end;
  char err[160];
} dec_t;

static void ws(dec_t *d) {
  while (d->p < d->end && (*d->p == ' ' || *d->p == '\t' || *d->p == '\n' || *d->p == '\r')) d->p++;
}

static int dec_fail(dec_t *d, const char *what) {
  if (d->p >= d->end)
    snprintf(d->err, sizeof d->err, "unexpected end of input");
  else
    snprintf(d->err, sizeof d->err, "%s at byte %ld", what, (long)(d->p - d->start));
  return -1;
}

static int hex4(const unsigned char *p, uint32_t *v) {
  *v = 0;
  for (int i = 0; i < 4; i++) {
    unsigned char c = p[i];
    *v <<= 4;
    if (c >= '0' && c <= '9') *v |= c - '0';
    else if (c >= 'a' && c <= 'f') *v |= c - 'a' + 10;
    else if (c >= 'A' && c <= 'F') *v |= c - 'A' + 10;
    else return -1;
  }
  return 0;
}

static void utf8_put(luaL_Buffer *b, uint32_t cp) {
  if (cp < 0x80) luaL_addchar(b, (char)cp);
  else if (cp < 0x800) {
    luaL_addchar(b, (char)(0xC0 | (cp >> 6)));
    luaL_addchar(b, (char)(0x80 | (cp & 0x3F)));
  } else if (cp < 0x10000) {
    luaL_addchar(b, (char)(0xE0 | (cp >> 12)));
    luaL_addchar(b, (char)(0x80 | ((cp >> 6) & 0x3F)));
    luaL_addchar(b, (char)(0x80 | (cp & 0x3F)));
  } else {
    luaL_addchar(b, (char)(0xF0 | (cp >> 18)));
    luaL_addchar(b, (char)(0x80 | ((cp >> 12) & 0x3F)));
    luaL_addchar(b, (char)(0x80 | ((cp >> 6) & 0x3F)));
    luaL_addchar(b, (char)(0x80 | (cp & 0x3F)));
  }
}

/* A string at d->p (after its quote is checked), pushed. */
static int dec_string(dec_t *d) {
  d->p++;
  const unsigned char *run = d->p;
  /* The common case: no escapes. */
  while (d->p < d->end && *d->p != '"' && *d->p != '\\' && *d->p >= 0x20) d->p++;
  if (d->p < d->end && *d->p == '"') {
    if (!valid_utf8(run, (size_t)(d->p - run))) return dec_fail(d, "invalid UTF-8");
    lua_pushlstring(d->L, (const char *)run, (size_t)(d->p - run));
    d->p++;
    return 0;
  }
  luaL_Buffer b;
  luaL_buffinit(d->L, &b);
  luaL_addlstring(&b, (const char *)run, (size_t)(d->p - run));
  for (;;) {
    if (d->p >= d->end) return dec_fail(d, "unterminated string");
    unsigned char c = *d->p;
    if (c == '"') break;
    if (c < 0x20) return dec_fail(d, "control character in a string");
    if (c != '\\') {
      luaL_addchar(&b, (char)c);
      d->p++;
      continue;
    }
    if (d->p + 1 >= d->end) return dec_fail(d, "unterminated string");
    unsigned char e = d->p[1];
    d->p += 2;
    switch (e) {
      case '"': luaL_addchar(&b, '"'); break;
      case '\\': luaL_addchar(&b, '\\'); break;
      case '/': luaL_addchar(&b, '/'); break;
      case 'b': luaL_addchar(&b, '\b'); break;
      case 'f': luaL_addchar(&b, '\f'); break;
      case 'n': luaL_addchar(&b, '\n'); break;
      case 'r': luaL_addchar(&b, '\r'); break;
      case 't': luaL_addchar(&b, '\t'); break;
      case 'u': {
        uint32_t cp;
        if (d->p + 4 > d->end || hex4(d->p, &cp)) return dec_fail(d, "invalid \\u escape");
        d->p += 4;
        if (cp >= 0xD800 && cp <= 0xDBFF) {
          uint32_t lo;
          if (d->p + 6 > d->end || d->p[0] != '\\' || d->p[1] != 'u' || hex4(d->p + 2, &lo) ||
              lo < 0xDC00 || lo > 0xDFFF)
            return dec_fail(d, "invalid surrogate pair");
          d->p += 6;
          cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
        } else if (cp >= 0xDC00 && cp <= 0xDFFF)
          return dec_fail(d, "invalid surrogate");
        utf8_put(&b, cp);
        break;
      }
      default:
        d->p -= 1;
        return dec_fail(d, "invalid escape");
    }
  }
  luaL_pushresult(&b);
  size_t n;
  const char *s = lua_tolstring(d->L, -1, &n);
  if (!valid_utf8((const unsigned char *)s, n)) return dec_fail(d, "invalid UTF-8");
  d->p++;
  return 0;
}

static int dec_number(dec_t *d) {
  const unsigned char *s = d->p;
  int isfloat = 0;
  if (d->p < d->end && *d->p == '-') d->p++;
  if (d->p >= d->end) return dec_fail(d, "invalid number");
  if (*d->p == '0') d->p++;
  else if (*d->p >= '1' && *d->p <= '9')
    while (d->p < d->end && *d->p >= '0' && *d->p <= '9') d->p++;
  else
    return dec_fail(d, "invalid number");
  if (d->p < d->end && *d->p == '.') {
    isfloat = 1;
    d->p++;
    if (d->p >= d->end || *d->p < '0' || *d->p > '9') return dec_fail(d, "invalid number");
    while (d->p < d->end && *d->p >= '0' && *d->p <= '9') d->p++;
  }
  if (d->p < d->end && (*d->p == 'e' || *d->p == 'E')) {
    isfloat = 1;
    d->p++;
    if (d->p < d->end && (*d->p == '+' || *d->p == '-')) d->p++;
    if (d->p >= d->end || *d->p < '0' || *d->p > '9') return dec_fail(d, "invalid number");
    while (d->p < d->end && *d->p >= '0' && *d->p <= '9') d->p++;
  }
  char tmp[400];
  size_t n = (size_t)(d->p - s);
  if (n >= sizeof tmp) return dec_fail(d, "number too long");
  memcpy(tmp, s, n);
  tmp[n] = 0;
  if (!isfloat) {
    errno = 0;
    long long v = strtoll(tmp, NULL, 10);
    if (errno != ERANGE) {
      lua_pushinteger(d->L, (lua_Integer)v);
      return 0;
    }
  }
  lua_pushnumber(d->L, strtod(tmp, NULL));
  return 0;
}

static int dec_value(dec_t *d, int depth);

static int dec_object(dec_t *d, int depth) {
  lua_State *L = d->L;
  d->p++;
  lua_newtable(L);
  int obj = lua_gettop(L);
  lua_newtable(L);
  int keys = lua_gettop(L);
  int n = 0;
  ws(d);
  if (d->p < d->end && *d->p == '}') {
    d->p++;
  } else {
    for (;;) {
      ws(d);
      if (d->p >= d->end || *d->p != '"') return dec_fail(d, "expected a key");
      if (dec_string(d)) return -1;
      ws(d);
      if (d->p >= d->end || *d->p != ':') return dec_fail(d, "expected ':'");
      d->p++;
      ws(d);
      if (dec_value(d, depth + 1)) return -1;
      /* The first value of a repeated key is the one kept. */
      lua_pushvalue(L, -2);
      if (lua_rawget(L, obj) == LUA_TNIL) {
        lua_pop(L, 1);
        lua_pushvalue(L, -2);
        lua_rawseti(L, keys, ++n);
        lua_rawset(L, obj);
      } else
        lua_pop(L, 3);
      ws(d);
      if (d->p < d->end && *d->p == ',') {
        d->p++;
        continue;
      }
      if (d->p < d->end && *d->p == '}') {
        d->p++;
        break;
      }
      return dec_fail(d, "expected ',' or '}'");
    }
  }
  push_shape(L, keys);
  lua_setmetatable(L, obj);
  lua_pop(L, 1);
  return 0;
}

static int dec_array(dec_t *d, int depth) {
  lua_State *L = d->L;
  d->p++;
  lua_newtable(L);
  int arr = lua_gettop(L);
  lua_Integer i = 0;
  ws(d);
  if (d->p < d->end && *d->p == ']') {
    d->p++;
  } else {
    for (;;) {
      ws(d);
      if (dec_value(d, depth + 1)) return -1;
      lua_rawseti(L, arr, ++i);
      ws(d);
      if (d->p < d->end && *d->p == ',') {
        d->p++;
        continue;
      }
      if (d->p < d->end && *d->p == ']') {
        d->p++;
        break;
      }
      return dec_fail(d, "expected ',' or ']'");
    }
  }
  push_reg(L, K_ARRAY);
  lua_setmetatable(L, arr);
  return 0;
}

static int dec_value(dec_t *d, int depth) {
  if (depth > MAX_DEPTH) return dec_fail(d, "nesting too deep");
  luaL_checkstack(d->L, 6, "nesting");
  ws(d);
  if (d->p >= d->end) return dec_fail(d, "unexpected end of input");
  switch (*d->p) {
    case '{': return dec_object(d, depth);
    case '[': return dec_array(d, depth);
    case '"': return dec_string(d);
    case 't':
      if (d->end - d->p >= 4 && memcmp(d->p, "true", 4) == 0) {
        d->p += 4;
        lua_pushboolean(d->L, 1);
        return 0;
      }
      break;
    case 'f':
      if (d->end - d->p >= 5 && memcmp(d->p, "false", 5) == 0) {
        d->p += 5;
        lua_pushboolean(d->L, 0);
        return 0;
      }
      break;
    case 'n':
      if (d->end - d->p >= 4 && memcmp(d->p, "null", 4) == 0) {
        d->p += 4;
        push_reg(d->L, K_NULL);
        return 0;
      }
      break;
    default:
      if (*d->p == '-' || (*d->p >= '0' && *d->p <= '9')) return dec_number(d);
  }
  return dec_fail(d, "unexpected byte");
}

/* Decodes `n` bytes at `s`, the value pushed; 0, or -1 with d.err set. */
static int from_json(lua_State *L, const char *s, size_t n, char *err, size_t err_size) {
  int top = lua_gettop(L);
  dec_t d = {L, (const unsigned char *)s, (const unsigned char *)s, (const unsigned char *)s + n,
             {0}};
  int status = dec_value(&d, 0);
  if (!status) {
    ws(&d);
    if (d.p != d.end) status = dec_fail(&d, "text after the value");
  }
  if (status) {
    lua_settop(L, top);
    snprintf(err, err_size, "%s", d.err);
    return -1;
  }
  lua_settop(L, top + 1);
  return 0;
}

static int l_json_decode(lua_State *L) {
  if (lua_type(L, 1) != LUA_TSTRING) return script_raise(L, "json.decode: expects a string");
  size_t n;
  const char *s = lua_tolstring(L, 1, &n);
  if (!lua_isnoneornil(L, 2)) {
    if (!lua_istable(L, 2)) return script_raise(L, "json.decode: options must be a table");
    /* lazy: the built-in Lua step's choice of how to build the tables; this
     * one builds them all at once either way, but refuses what it refuses. */
    lua_pushliteral(L, "lazy");
    int lazy = lua_rawget(L, 2);
    if (lazy != LUA_TNIL && lazy != LUA_TBOOLEAN)
      return script_raise(L, "json.decode: lazy must be true or false");
  }
  lua_settop(L, 1);
  char err[160];
  if (from_json(L, s, n, err, sizeof err)) return script_raise(L, "json.decode: %s", err);
  return 1;
}

/* Remembers a string json.encode returned, at most 8, so a body returned as
 * it came from one is known (`__encoded_kind`). Eight is Script's bound
 * (`@max_encoded` in Script.Lua): a script that encodes a string per record
 * does not keep every one alive, and a body encoded longer ago than that
 * keeps the message's content type, on both steps. */
static void note_encoded(lua_State *L, int idx) {
  idx = lua_absindex(L, idx);
  push_reg(L, K_ENCODED);
  int ring = lua_gettop(L);
  for (int i = 8; i > 1; i--) {
    lua_rawgeti(L, ring, i - 1);
    lua_rawseti(L, ring, i);
  }
  lua_pushvalue(L, idx);
  lua_rawseti(L, ring, 1);
  lua_pop(L, 1);
}

/* __encoded_kind(s): 1 when json.encode returned `s` in this call, else 0. */
static int l_encoded_kind(lua_State *L) {
  int kind = 0;
  if (lua_type(L, 1) == LUA_TSTRING) {
    push_reg(L, K_ENCODED);
    for (int i = 1; i <= 8 && !kind; i++) {
      lua_rawgeti(L, -1, i);
      if (lua_rawequal(L, -1, 1)) kind = 1;
      lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
  lua_pushinteger(L, kind);
  return 1;
}

/* __json_encode(value, omit): the text; `omit` is OMIT_* added up, 0 when
 * left out. */
static int l_json_encode(lua_State *L) {
  luaL_checkany(L, 1);
  if (to_json(L, 1, (int)luaL_optinteger(L, 2, 0))) return script_raise(L, "json.encode: %s", lua_tostring(L, -1));
  note_encoded(L, -1);
  return 1;
}

/* ===================================================================== */
/* obj and arr                                                            */
/* ===================================================================== */

static int l_obj(lua_State *L) {
  int n = lua_gettop(L);
  if (n % 2)
    return script_raise(L, "obj: keys and values must come in pairs (an odd number of arguments)");
  lua_createtable(L, 0, n / 2);
  int obj = lua_gettop(L);
  lua_createtable(L, n / 2, 0);
  int keys = lua_gettop(L);
  int k = 0;
  for (int i = 1; i < n; i += 2) {
    char tmp[64];
    if (lua_type(L, i) == LUA_TSTRING)
      lua_pushvalue(L, i);
    else if (lua_type(L, i) == LUA_TNUMBER) {
      number_text(L, i, tmp, sizeof tmp);
      lua_pushstring(L, tmp);
    } else
      return script_raise(L, "obj: a key must be a string");
    if (is_reg(L, i + 1, K_OMIT)) {
      lua_pop(L, 1);
      continue;
    }
    lua_pushvalue(L, -1);
    if (lua_rawget(L, obj) != LUA_TNIL) {
      lua_pop(L, 2);
      continue;
    }
    lua_pop(L, 1);
    lua_pushvalue(L, -1);
    lua_rawseti(L, keys, ++k);
    if (lua_isnil(L, i + 1))
      push_reg(L, K_NULL);
    else
      lua_pushvalue(L, i + 1);
    lua_rawset(L, obj);
  }
  push_shape(L, keys);
  lua_setmetatable(L, obj);
  lua_settop(L, obj);
  return 1;
}

static int l_arr(lua_State *L) {
  int n = lua_gettop(L);
  lua_createtable(L, n, 0);
  int arr = lua_gettop(L);
  lua_Integer k = 0;
  for (int i = 1; i <= n; i++) {
    if (is_reg(L, i, K_OMIT)) continue;
    if (lua_isnil(L, i))
      push_reg(L, K_NULL);
    else
      lua_pushvalue(L, i);
    lua_rawseti(L, arr, ++k);
  }
  push_reg(L, K_ARRAY);
  lua_setmetatable(L, arr);
  return 1;
}

/* __shape(t, keys, nulls): gives `t` the object metatable of `keys`, and
 * their order as if it was written with them, so that it outlasts another
 * metatable; those in the set `nulls`, or none for nil, had no value. */
static int l_set_shape(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  luaL_checktype(L, 2, LUA_TTABLE);
  lua_settop(L, 3);
  int n = (int)lua_rawlen(L, 2);
  push_shape(L, 2);
  lua_getfield(L, 4, "__keys");
  /* The shape's own keys serve as the names, once the array is just them: a
   * table of names beside them would be kept for every shape. */
  Table *names = (Table *)lua_topointer(L, 5);
  if (luaH_realasize(names) != (unsigned)n || !isdummy(names)) luaH_resize(L, names, (unsigned)n, 0);
  Table *t = (Table *)lua_topointer(L, 1);
  set_names(L, t, names);
  for (int i = 1; i <= n && !lua_isnil(L, 3); i++) {
    lua_rawgeti(L, 2, i);
    if (lua_rawget(L, 3) != LUA_TNIL) note_null(L, t, (unsigned)i - 1);
    lua_pop(L, 1);
  }
  lua_settop(L, 4);
  lua_setmetatable(L, 1);
  lua_settop(L, 1);
  return 1;
}

/* __keys(t): the recorded key order of an object, or nil; then, for a
 * written table, the set of those that are null now, or nil for none. */
static int l_keys(lua_State *L) {
  if (lua_type(L, 1) != LUA_TTABLE) return 0;
  Table *t = (Table *)lua_topointer(L, 1);
  if (t->written) {
    unsigned n = names_count(t->written);
    TValue names;
    sethvalue(L, &names, t->written);
    push_value(L, &names); /* the table itself: the prelude only reads it */
    if (!any_null_now(t)) return 1;
    lua_newtable(L);
    for (unsigned i = 0; i < n; i++) {
      if (!null_now(t, i)) continue;
      push_value(L, &t->written->array[i]);
      lua_pushboolean(L, 1);
      lua_rawset(L, -3);
    }
    return 2;
  }
  if (!lua_getmetatable(L, 1)) return 0;
  if (lua_getfield(L, -1, "__keys") != LUA_TTABLE) return 0;
  return 1;
}

/* ===================================================================== */
/* Host calls and bodies                                                  */
/* ===================================================================== */

/* __host(op, ...): the host's answer, a table (the operation's JSON array).
 * A failure is raised as a typed error, {kind = "host", type, message},
 * that a pcall in the script may catch. */
static int l_host(lua_State *L) {
  size_t op_len;
  const char *op = luaL_checklstring(L, 1, &op_len);
  int n = lua_gettop(L);
  /* Trailing nils are arguments left out, not nulls. */
  while (n > 1 && lua_isnil(L, n)) n--;

  buf_t b = {0};
  walk_t w = {.L = L, .b = &b};
  /* A table given is inputs or options, but for the value of a store and
   * the one to answer for a missing key. */
  int value = strcmp(op, "store.put") == 0 || strcmp(op, "store.get") == 0 ? 4 : 0;
  buf_byte(&b, '[');
  for (int i = 2; i <= n; i++) {
    w.omit = i == value ? 0 : NOT_GIVEN;
    if (i > 2) buf_byte(&b, ',');
    int top = lua_gettop(L);
    int status = walk(&w, i, 0);
    lua_settop(L, top);
    if (status) {
      buf_free(&b);
      return script_raise(L, "%s: %s", op, w.err);
    }
  }
  buf_byte(&b, ']');
  if (b.failed) {
    buf_free(&b);
    lua_pushliteral(L, "not enough memory");
    return lua_error(L);
  }

  alternera_bytes answer, type, message;
  /* In a record script's setup the answer may come from the setup log. */
  int status = alternera_setup_host(op, op_len, b.p, b.n, &answer, &type, &message);
  buf_free(&b);
  if (status == ALTERNERA_HOST_REFUSED) {
    lua_pushliteral(L, "not enough memory");
    return lua_error(L);
  }
  if (status == ALTERNERA_HOST_FAILED) {
    lua_createtable(L, 0, 3);
    lua_pushliteral(L, "host");
    lua_setfield(L, -2, "kind");
    lua_pushlstring(L, type.ptr ? type.ptr : "", type.len);
    lua_setfield(L, -2, "type");
    lua_pushlstring(L, message.ptr ? message.ptr : "", message.len);
    lua_setfield(L, -2, "message");
    alternera_host_release();
    push_reg(L, K_TYPED);
    lua_setmetatable(L, -2);
    return lua_error(L);
  }
  char err[160];
  int bad = from_json(L, answer.ptr, answer.len, err, sizeof err);
  alternera_host_release();
  if (bad) return script_raise(L, "%s: the proxy's answer is not JSON (%s)", op, err);
  if (!lua_istable(L, -1)) lua_newtable(L);
  return 1;
}

/* __body(which, size): the whole body of a side as a string, or nil when
 * the step holds none. `size` is what the host said it holds, so the
 * buffer is allocated once. */
static int l_body(lua_State *L) {
  int which = (int)luaL_checkinteger(L, 1);
  lua_Integer hint = luaL_optinteger(L, 2, 0);
  if (which != ALTERNERA_REQUEST_BODY && which != ALTERNERA_RESPONSE_BODY) return 0;
  lua_settop(L, 0);
  luaL_Buffer b;
  luaL_buffinitsize(L, &b, hint > 0 ? (size_t)hint + 1 : ALT_BODY_PIECE);
  int64_t offset = 0;
  for (;;) {
    /* Within the size the host gave, plus the one byte that finds the end,
     * so the buffer is not grown past the body. */
    size_t want = ALT_BODY_PIECE;
    if (hint > 0 && (size_t)hint + 1 > (size_t)offset && (size_t)hint + 1 - (size_t)offset < want)
      want = (size_t)hint + 1 - (size_t)offset;
    char *at = luaL_prepbuffsize(&b, want);
    int32_t got = alternera_body_read(which, offset, at, (int32_t)want);
    if (got < 0) {
      luaL_pushresult(&b);
      lua_pushnil(L);
      return 1;
    }
    if (got == 0) break;
    luaL_addsize(&b, (size_t)got);
    offset += got;
  }
  luaL_pushresult(&b);
  return 1;
}

/* ===================================================================== */
/* Time and identifiers                                                   */
/* ===================================================================== */

/* Days since 1970-01-01 of a proleptic Gregorian date, and back. */
static int64_t days_from_civil(int64_t y, int m, int d) {
  y -= m <= 2;
  int64_t era = (y >= 0 ? y : y - 399) / 400;
  int64_t yoe = y - era * 400;
  int64_t doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
  int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  return era * 146097 + doe - 719468;
}

static void civil_from_days(int64_t z, int64_t *y, int *m, int *d) {
  z += 719468;
  int64_t era = (z >= 0 ? z : z - 146096) / 146097;
  int64_t doe = z - era * 146097;
  int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
  int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
  int64_t mp = (5 * doy + 2) / 153;
  *d = (int)(doy - (153 * mp + 2) / 5 + 1);
  *m = (int)(mp < 10 ? mp + 3 : mp - 9);
  *y = yoe + era * 400 + (*m <= 2);
}

/* Unix microseconds as ISO 8601 in UTC, with `precision` digits of the
 * second (0 to 6), as Elixir's DateTime.to_iso8601 writes them. */
static void push_iso(lua_State *L, int64_t us, int precision) {
  int64_t secs = us >= 0 ? us / 1000000 : -((-us + 999999) / 1000000);
  int64_t frac = us - secs * 1000000;
  int64_t days = secs >= 0 ? secs / 86400 : -((-secs + 86399) / 86400);
  int64_t rem = secs - days * 86400;
  int64_t y;
  int m, d;
  civil_from_days(days, &y, &m, &d);
  char out[64];
  int n = snprintf(out, sizeof out, "%04lld-%02d-%02dT%02d:%02d:%02d", (long long)y, m, d,
                   (int)(rem / 3600), (int)(rem % 3600 / 60), (int)(rem % 60));
  if (precision > 0) {
    char digits[8];
    snprintf(digits, sizeof digits, "%06lld", (long long)frac);
    n += snprintf(out + n, sizeof out - (size_t)n, ".%.*s", precision, digits);
  }
  snprintf(out + n, sizeof out - (size_t)n, "Z");
  lua_pushstring(L, out);
}

/* Lua's own clock reads: `time` (math's first seed when the library opens,
 * sort's pivot) and `clock` (the pivot), in place of the C library's. `time`
 * is 0 while the module is pre-initialised, so no build's time is in the
 * snapshot and two builds give the same bytes; the C library's `clock`
 * (wasi-emulated-process-clocks) reads the time when the module starts,
 * which would be the build's. In a record script's setup both come from
 * its log: `math.randomseed()` and a sort there end the same in each batch. */
static int alt_preinitialising = 0;

time_t time(time_t *out) {
  struct timespec ts = {0};
  if (!alt_preinitialising && !alternera_setup_replaying()) clock_gettime(CLOCK_REALTIME, &ts);
  int64_t seconds = ts.tv_sec;
  alternera_setup_value(&seconds, sizeof seconds);
  if (out) *out = seconds;
  return seconds;
}

clock_t clock(void) {
  struct timespec ts = {0};
  if (!alternera_setup_replaying()) clock_gettime(CLOCK_MONOTONIC, &ts);
  int64_t ticks = (int64_t)ts.tv_sec * CLOCKS_PER_SEC + ts.tv_nsec / (1000000000 / CLOCKS_PER_SEC);
  alternera_setup_value(&ticks, sizeof ticks);
  return (clock_t)ticks;
}

/* The clock and the random source, through a record script's setup log
 * (alternera_records.h); outside its setup, as they are. */
static int64_t now_us(void) {
  int64_t us = 0;
  if (!alternera_setup_replaying()) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    us = (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
  }
  alternera_setup_value(&us, sizeof us);
  return us;
}

static int entropy(void *out, size_t n) {
  if (!alternera_setup_replaying() && getentropy(out, n) != 0) return -1;
  alternera_setup_value(out, n);
  return 0;
}

/* now([format]): "2026-10-23T18:50:03Z", or Unix milliseconds ("ms") or
 * seconds ("unix") as integers. */
static int l_now(lua_State *L) {
  int64_t us = now_us();
  if (lua_isnoneornil(L, 1)) {
    push_iso(L, us - us % 1000000, 0);
    return 1;
  }
  const char *format = lua_type(L, 1) == LUA_TSTRING ? lua_tostring(L, 1) : NULL;
  if (format && strcmp(format, "iso") == 0) {
    push_iso(L, us - us % 1000000, 0);
  } else if (format && strcmp(format, "ms") == 0) {
    lua_pushinteger(L, us / 1000);
  } else if (format && strcmp(format, "unix") == 0) {
    lua_pushinteger(L, us / 1000000);
  } else if (format) {
    return script_raise(L, "now: the format is \"iso\", \"ms\" or \"unix\"; got \"%s\"", format);
  } else {
    return script_raise(L, "now: the format is \"iso\", \"ms\" or \"unix\"; got %s",
                        luaL_typename(L, 1));
  }
  return 1;
}

static int digits(const char *s, int n, int *out) {
  int v = 0;
  for (int i = 0; i < n; i++) {
    if (s[i] < '0' || s[i] > '9') return -1;
    v = v * 10 + (s[i] - '0');
  }
  *out = v;
  return 0;
}

/* Reads ISO 8601 (extended) with an offset, as Elixir's
 * DateTime.from_iso8601 does: Unix microseconds and the fraction's
 * precision; NULL, or why it is not one. */
static const char *parse_iso(const char *s, size_t n, int64_t *us, int *precision) {
  int y, mo, d, h, mi, se;
  if (n < 19) return "invalid_format";
  if (digits(s, 4, &y) || s[4] != '-' || digits(s + 5, 2, &mo) || s[7] != '-' ||
      digits(s + 8, 2, &d) || (s[10] != 'T' && s[10] != 't' && s[10] != ' ') ||
      digits(s + 11, 2, &h) || s[13] != ':' || digits(s + 14, 2, &mi) || s[16] != ':' ||
      digits(s + 17, 2, &se))
    return "invalid_format";
  size_t at = 19;
  int64_t frac = 0;
  int prec = 0;
  if (at < n && (s[at] == '.' || s[at] == ',')) {
    at++;
    size_t start = at;
    while (at < n && s[at] >= '0' && s[at] <= '9') {
      if (at - start < 6) {
        frac = frac * 10 + (s[at] - '0');
        prec++;
      }
      at++;
    }
    if (at == start) return "invalid_format";
    for (int i = prec; i < 6; i++) frac *= 10;
  }
  int offset = 0;
  if (at >= n) return "missing_offset";
  if (s[at] == 'Z' || s[at] == 'z') {
    at++;
  } else if (s[at] == '+' || s[at] == '-') {
    int sign = s[at] == '-' ? -1 : 1, oh = 0, om = 0;
    at++;
    if (at + 2 > n || digits(s + at, 2, &oh)) return "invalid_format";
    at += 2;
    if (at < n && s[at] == ':') at++;
    if (at + 2 <= n && digits(s + at, 2, &om) == 0) at += 2;
    if (oh > 23 || om > 59) return "invalid_format";
    offset = sign * (oh * 3600 + om * 60);
  } else {
    return "invalid_format";
  }
  if (at != n) return "invalid_format";
  static const int month_days[] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
  int leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
  if (mo < 1 || mo > 12 || d < 1 || d > month_days[mo - 1] + (mo == 2 && leap))
    return "invalid_date";
  if (h > 23 || mi > 59 || se > 59) return "invalid_time";
  int64_t secs = days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + se - offset;
  *us = secs * 1000000 + frac;
  *precision = prec;
  return NULL;
}

/* time.add(t, seconds): t moved by seconds, the same kind back. */
static int l_time_add(lua_State *L) {
  if (lua_gettop(L) < 2 || lua_type(L, 2) != LUA_TNUMBER)
    return script_raise(L, "time.add: expects a time and a number of seconds");
  if (lua_type(L, 1) == LUA_TNUMBER) {
    lua_settop(L, 2);
    /* Lua's integer addition wraps at 64 bits; a time past that is out of
     * range, as it is for ISO text. */
    lua_Integer sum;
    if (lua_isinteger(L, 1) && lua_isinteger(L, 2) &&
        __builtin_add_overflow(lua_tointeger(L, 1), lua_tointeger(L, 2), &sum))
      return script_raise(L, "time.add: the number of seconds is out of range");
    lua_arith(L, LUA_OPADD);
    if (!lua_isinteger(L, -1)) {
      lua_Number v = lua_tonumber(L, -1);
      lua_Integer i;
      if (v == floor(v) && lua_numbertointeger(v, &i)) {
        lua_pop(L, 1);
        lua_pushinteger(L, i);
      }
    }
    return 1;
  }
  if (lua_type(L, 1) != LUA_TSTRING)
    return script_raise(L, "time.add: the time must be ISO 8601 text or a Unix number");
  size_t n;
  const char *s = lua_tolstring(L, 1, &n);
  int64_t us;
  int precision;
  const char *why = parse_iso(s, n, &us, &precision);
  if (why) return script_raise(L, "time.add: \"%s\" is not an ISO 8601 time (%s)", s, why);
  double ms = round(lua_tonumber(L, 2) * 1000.0);
  if (!isfinite(ms) || fabs(ms) > 9.0e15)
    return script_raise(L, "time.add: the number of seconds is out of range");
  int64_t moved = (int64_t)ms;
  if (moved % 1000 != 0 && precision < 3) precision = 3;
  push_iso(L, us + moved * 1000, precision);
  return 1;
}

/* uuid(): a random UUID, version 4. */
static int l_uuid(lua_State *L) {
  unsigned char b[16];
  if (entropy(b, sizeof b) != 0) return script_raise(L, "uuid: no random source");
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  char out[37];
  static const char hex[] = "0123456789abcdef";
  int at = 0;
  for (int i = 0; i < 16; i++) {
    if (i == 4 || i == 6 || i == 8 || i == 10) out[at++] = '-';
    out[at++] = hex[b[i] >> 4];
    out[at++] = hex[b[i] & 15];
  }
  out[at] = 0;
  lua_pushstring(L, out);
  return 1;
}

/* ===================================================================== */
/* Errors                                                                 */
/* ===================================================================== */

/* The message an error that reached the top reads with: "line N: ...". A
 * typed error (fail, a host call's) passes as it is. */
static int msgh(lua_State *L) {
  if (lua_type(L, 1) == LUA_TTABLE && lua_getmetatable(L, 1)) {
    push_reg(L, K_TYPED);
    int typed = lua_rawequal(L, -1, -2);
    lua_pop(L, 2);
    if (typed) {
      lua_settop(L, 1);
      return 1;
    }
  }
  const char *msg;
  if (lua_type(L, 1) == LUA_TSTRING)
    msg = lua_tostring(L, 1);
  else if (luaL_callmeta(L, 1, "__tostring") && lua_type(L, -1) == LUA_TSTRING)
    msg = lua_tostring(L, -1);
  else
    msg = lua_pushfstring(L, "(error object is a %s value)", luaL_typename(L, 1));
  if (strncmp(msg, "line ", 5) == 0) {
    lua_pushstring(L, msg);
    return 1;
  }
  /* Lua's own position for the script's chunk, "script:N: ". */
  int line_at = 0, at = 0;
  if (sscanf(msg, "script:%d: %n", &line_at, &at) == 1 && at > 0) {
    lua_pushfstring(L, "line %d: %s", line_at, msg + at);
    return 1;
  }
  int line = script_line(L);
  if (line > 0)
    lua_pushfstring(L, "line %d: %s", line, msg);
  else
    lua_pushstring(L, msg);
  return 1;
}

/* A function of the API written in Lua (the prelude's), called through C.
 * A script's `return f(...)` puts a Lua `f` in its own frame's place, so an
 * error `f` raises would carry no line; a C function in a tail call keeps
 * its caller's frame, so through this one the script's frame stays on the
 * stack and `msgh` finds the line of the call there. */
static int l_through(lua_State *L) {
  int n = lua_gettop(L);
  lua_pushvalue(L, lua_upvalueindex(1));
  lua_insert(L, 1);
  lua_call(L, n, LUA_MULTRET);
  return lua_gettop(L);
}

/* Every Lua function of the table at `t`, and of the tables it holds
 * `depth` levels down, put behind `l_through`; `globals` is not walked
 * twice (it holds itself as `_G`). */
static void through_all(lua_State *L, int t, int depth, int globals) {
  t = lua_absindex(L, t);
  lua_pushnil(L);
  while (lua_next(L, t)) {
    if (lua_type(L, -1) == LUA_TFUNCTION && !lua_iscfunction(L, -1)) {
      lua_pushcclosure(L, l_through, 1);
      lua_pushvalue(L, -2);
      lua_insert(L, -2);
      lua_rawset(L, t); /* an existing key: allowed while walking */
    } else {
      if (depth > 0 && lua_type(L, -1) == LUA_TTABLE && !lua_rawequal(L, -1, globals))
        through_all(L, -1, depth - 1, globals);
      lua_pop(L, 1);
    }
  }
}

/* ===================================================================== */
/* The state                                                              */
/* ===================================================================== */

/* ===================================================================== */
/* Records: a Stream script's batch (alternera_records.h)                 */
/* ===================================================================== */

/* Per call: math.random from fresh entropy. */
static void alt_begin(void) {
  lua_State *L = alt_L;
  int64_t seed[2] = {0, 0};
  if (entropy(seed, sizeof seed) != 0) {
    seed[0] = now_us();
    seed[1] = seed[0] ^ 0x5851f42d4c957f2dLL;
  }
  push_reg(L, K_RANDOMSEED);
  lua_pushinteger(L, (lua_Integer)seed[0]);
  lua_pushinteger(L, (lua_Integer)seed[1]);
  lua_call(L, 2, 0);
}

/* The batch being run: its text, what is left of it, and what came of it. */
static struct {
  const char *at, *end;
  int started, flags;
  uint32_t records, left_out;
  buf_t out;
} batch;

/* __setup_done(): the setup ends; what follows is the batch's own, with
 * random numbers of its own. */
static int l_setup_done(lua_State *L) {
  switch (alternera_setup_end()) {
    case ALTERNERA_SETUP_TOO_LARGE:
      return script_raise(L,
                          "what the script reads at its top level and in head (stores, variables) "
                          "is over %d KB in all, and is needed again for every part of the body: "
                          "read less there, or read it in each",
                          ALTERNERA_SETUP_LOG_MAX / 1024);
    case ALTERNERA_SETUP_DIVERGED:
      return script_raise(L,
                          "the script's top level and head run again for every part of the body, "
                          "and did not read the same values in the same order this time");
  }
  alt_begin();
  return 0;
}

/* __batch(each, omit): every whole element of the text through `each`, what
 * it returned written to the batch's output. Nothing, or why what it
 * returned cannot be written. */
static int l_batch(lua_State *L) {
  int omit = (int)lua_tointeger(L, 2);
  for (;;) {
    lua_settop(L, 1);
    alternera_bytes element;
    int closed = 0;
    int got = batch.flags & ALTERNERA_ARRAY_CLOSED
                  ? ALTERNERA_CUT
                  : alternera_next_element(&batch.at, batch.end, batch.started, &element, &closed);
    if (closed) batch.flags |= ALTERNERA_ARRAY_CLOSED;
    if (got == ALTERNERA_BAD_ARRAY) batch.flags |= ALTERNERA_NOT_AN_ARRAY;
    if (got != ALTERNERA_ELEMENT) return 0;
    batch.started = 1;

    lua_pushvalue(L, 1);
    char err[160];
    if (from_json(L, element.ptr, element.len, err, sizeof err)) {
      batch.flags |= ALTERNERA_NOT_AN_ELEMENT;
      return 0;
    }
    lua_call(L, 1, 1);
    batch.records++;
    if (lua_isnil(L, -1)) {
      batch.left_out++;
      continue;
    }
    size_t mark = batch.out.n;
    if (mark) buf_byte(&batch.out, ',');
    walk_t w = {.L = L, .b = &batch.out, .omit = omit};
    int status = walk(&w, lua_gettop(L), 0);
    if (batch.out.failed) {
      lua_pushliteral(L, "not enough memory");
      return lua_error(L);
    }
    if (status) {
      lua_pushstring(L, w.err);
      return 1;
    }
    if (dropped(&w, mark, OMIT_NULL_ELEMENTS)) batch.left_out++;
  }
}

static void open_libs(lua_State *L) {
  static const luaL_Reg libs[] = {{LUA_GNAME, luaopen_base},       {LUA_TABLIBNAME, luaopen_table},
                                  {LUA_STRLIBNAME, luaopen_string}, {LUA_MATHLIBNAME, luaopen_math},
                                  {LUA_UTF8LIBNAME, luaopen_utf8},  {NULL, NULL}};
  for (const luaL_Reg *lib = libs; lib->func; lib++) {
    luaL_requiref(L, lib->name, lib->func, 1);
    lua_pop(L, 1);
  }
  static const char *gone[] = {"dofile", "loadfile", "load", "collectgarbage", "print", NULL};
  for (const char **g = gone; *g; g++) {
    lua_pushnil(L);
    lua_setglobal(L, *g);
  }
  lua_getglobal(L, "string");
  lua_pushnil(L);
  lua_setfield(L, -2, "dump");
  lua_pop(L, 1);

  /* math.random's state is seeded from the clock when the library opens;
   * every run reseeds it from WASI's random source instead (alt_begin). */
  lua_getglobal(L, "math");
  lua_getfield(L, -1, "randomseed");
  lua_setfield(L, LUA_REGISTRYINDEX, K_RANDOMSEED);
  lua_pop(L, 1);

  /* The markers. */
  lua_createtable(L, 0, 1);
  lua_pushliteral(L, "json.object");
  lua_setfield(L, -2, "__name");
  lua_setfield(L, LUA_REGISTRYINDEX, K_OBJECT);
  lua_createtable(L, 0, 1);
  lua_pushliteral(L, "json.array");
  lua_setfield(L, -2, "__name");
  lua_setfield(L, LUA_REGISTRYINDEX, K_ARRAY);
  static const char *plain[] = {K_NULL, K_OMIT, K_SHAPES, K_TYPED, K_ENCODED, NULL};
  for (const char **k = plain; *k; k++) {
    lua_newtable(L);
    lua_setfield(L, LUA_REGISTRYINDEX, *k);
  }

  push_reg(L, K_OMIT);
  alt_omit = lua_topointer(L, -1);
  lua_pop(L, 1);

  /* What the prelude builds the API from. */
  static const luaL_Reg fns[] = {{"pairs", l_pairs},
                                 {"obj", l_obj},
                                 {"arr", l_arr},
                                 {"__host", l_host},
                                 {"__body", l_body},
                                 {"__refused", l_refused},
                                 {"__json_decode", l_json_decode},
                                 {"__json_encode", l_json_encode},
                                 {"__encoded_kind", l_encoded_kind},
                                 {"__shape", l_set_shape},
                                 {"__keys", l_keys},
                                 {"__msgh", msgh},
                                 {"__now", l_now},
                                 {"__uuid", l_uuid},
                                 {"__time_add", l_time_add},
                                 {"__setup_done", l_setup_done},
                                 {"__batch", l_batch},
                                 {NULL, NULL}};
  lua_pushglobaltable(L);
  luaL_setfuncs(L, fns, 0);
  lua_pop(L, 1);
  lua_createtable(L, 0, 5);
  static const char *names[][2] = {{K_NULL, "null"},   {K_OMIT, "omit"},   {K_OBJECT, "object"},
                                   {K_ARRAY, "array"}, {K_TYPED, "typed"}, {NULL, NULL}};
  for (int i = 0; names[i][0]; i++) {
    push_reg(L, names[i][0]);
    lua_setfield(L, -2, names[i][1]);
  }
  lua_setglobal(L, "__markers");
}

/* The state, its libraries and the prelude, before the snapshot. */
static int setup(lua_State *L) {
  open_libs(L);
  if (luaL_loadbufferx(L, alt_prelude, sizeof(alt_prelude), "=prelude", "t") != LUA_OK)
    return lua_error(L);
  lua_call(L, 0, 1);
  lua_setfield(L, LUA_REGISTRYINDEX, K_API);
  lua_pushglobaltable(L);
  through_all(L, -1, 2, lua_gettop(L));
  lua_pop(L, 1);
  return 0;
}

/* Protected, so a refused allocation while setting up is an error here,
 * not a panic. */
static int alt_setup(void) {
  lua_State *L = lua_newstate(l_alloc, NULL);
  if (!L) return -1;
  lua_atpanic(L, l_panic);
  lua_pushcfunction(L, setup);
  if (lua_pcall(L, 0, 0, 0) != LUA_OK) return -1;
  alt_L = L;
  return 0;
}

/* Clears the shadow stack below this frame: what setting up left there goes
 * into the snapshot otherwise. The stack is first in memory (build.sh), so
 * it runs from address 0 up to this frame. */
static __attribute__((noinline)) void clear_stack(void) {
  volatile char *here = (volatile char *)__builtin_frame_address(0);
  for (volatile char *p = (volatile char *)16; p < here - 64; p++) *p = 0;
}

/* ===================================================================== */
/* Using an instance again                                                */
/* ===================================================================== */

/* The host may keep an instance for the next call of the same script
 * (`alternera_reset`, alternera_guest.h). Every table a script can reach is
 * recorded before the snapshot, with a copy of what it holds and its
 * metatable, and put back after each call: a script's globals go, and what
 * it changed in a library, a marker or the strings' metatable is undone. */
#define K_PRISTINE "alternera.pristine" /* table, copy, entries, metatable or false, … */
#define K_SCRIPT "alternera.script"     /* the last call's script, compiled */
#define PRISTINE_FIELDS 4

static int pristine_count;

/* Records the table at `t` and every table it leads to. 1 is the set of
 * tables seen, 2 the record. */
static void note_table(lua_State *L, int t) {
  luaL_checkstack(L, 12, NULL);
  lua_pushvalue(L, t);
  int seen = lua_rawget(L, 1) != LUA_TNIL;
  lua_pop(L, 1);
  if (seen) return;
  lua_pushvalue(L, t);
  lua_pushboolean(L, 1);
  lua_rawset(L, 1);

  lua_newtable(L);
  int copy = lua_gettop(L), entries = 0;
  lua_pushnil(L);
  while (lua_next(L, t)) {
    entries++;
    lua_pushvalue(L, -2);
    lua_insert(L, -2);
    lua_rawset(L, copy);
  }
  lua_pushvalue(L, t);
  lua_rawseti(L, 2, ++pristine_count);
  lua_pushvalue(L, copy);
  lua_rawseti(L, 2, ++pristine_count);
  lua_pushinteger(L, entries);
  lua_rawseti(L, 2, ++pristine_count);
  if (!lua_getmetatable(L, t)) lua_pushboolean(L, 0);
  lua_rawseti(L, 2, ++pristine_count);
  lua_settop(L, copy - 1);

  if (lua_getmetatable(L, t)) {
    note_table(L, lua_gettop(L));
    lua_pop(L, 1);
  }
  lua_pushnil(L);
  while (lua_next(L, t)) {
    if (lua_istable(L, -1)) note_table(L, lua_gettop(L));
    lua_pop(L, 1);
  }
}

static void note_pristine(lua_State *L) {
  lua_settop(L, 0);
  lua_newtable(L);
  lua_newtable(L);
  lua_pushglobaltable(L);
  note_table(L, 3);
  lua_settop(L, 2);
  lua_pushliteral(L, "");
  lua_getmetatable(L, 3);
  note_table(L, 4);
  static const char *markers[] = {K_NULL, K_OMIT, K_OBJECT, K_ARRAY, K_TYPED, NULL};
  for (const char **k = markers; *k; k++) {
    lua_settop(L, 2);
    push_reg(L, *k);
    note_table(L, 3);
  }
  lua_settop(L, 2);
  lua_setfield(L, LUA_REGISTRYINDEX, K_PRISTINE);
  lua_settop(L, 0);
}

/* Puts the recorded tables back. */
static int l_restore(lua_State *L) {
  lua_settop(L, 0);
  push_reg(L, K_PRISTINE);
  for (int i = 0; i < pristine_count; i += PRISTINE_FIELDS) {
    lua_settop(L, 1);
    lua_rawgeti(L, 1, i + 1); /* 2: the table */
    lua_rawgeti(L, 1, i + 2); /* 3: its copy */
    lua_rawgeti(L, 1, i + 3);
    lua_Integer entries = lua_tointeger(L, -1), kept = 0;
    lua_pop(L, 1);

    lua_pushnil(L);
    while (lua_next(L, 2)) { /* 4: key, 5: value, 6: the value it had */
      lua_pushvalue(L, 4);
      int had = lua_rawget(L, 3) != LUA_TNIL;
      if (!lua_rawequal(L, 5, 6)) {
        lua_pushvalue(L, 4);
        lua_pushvalue(L, 6);
        lua_rawset(L, 2); /* an existing key: allowed while walking */
      }
      kept += had;
      lua_settop(L, 4);
    }
    if (kept != entries) {
      lua_pushnil(L);
      while (lua_next(L, 3)) {
        lua_pushvalue(L, 4);
        if (lua_rawget(L, 2) == LUA_TNIL) {
          lua_pushvalue(L, 4);
          lua_pushvalue(L, 5);
          lua_rawset(L, 2);
        }
        lua_settop(L, 4);
      }
    }

    lua_settop(L, 3);
    lua_rawgeti(L, 1, i + 4); /* 4: its metatable, or false */
    if (!lua_getmetatable(L, 2)) lua_pushboolean(L, 0);
    if (!lua_rawequal(L, 4, 5)) {
      lua_settop(L, 4);
      if (!lua_toboolean(L, 4)) {
        lua_pop(L, 1);
        lua_pushnil(L);
      }
      lua_setmetatable(L, 2);
    }
  }

  /* What the glue and the prelude keep of a call. */
  lua_newtable(L);
  lua_setfield(L, LUA_REGISTRYINDEX, K_ENCODED);
  lua_newtable(L);
  lua_setfield(L, LUA_REGISTRYINDEX, K_SHAPES);
  shapes_count = 0;
  push_reg(L, K_API);
  lua_getfield(L, -1, "forget");
  lua_call(L, 0, 0);

  /* The compiled script's one upvalue is _ENV, which a script can assign. */
  push_reg(L, K_SCRIPT);
  if (lua_isfunction(L, -1)) {
    lua_pushglobaltable(L);
    lua_setupvalue(L, -2, 1);
  }
  return 0;
}

/* Whether a table with a finalizer is alive: it would run the script's code
 * in a later call. Lua's own string buffers are userdata with one, which no
 * script can make, so only tables count. */
static int finalizer_waits(lua_State *L) {
  for (GCObject *o = G(L)->finobj; o; o = o->next)
    if (o->tt == LUA_VTABLE) return 1;
  for (GCObject *o = G(L)->tobefnz; o; o = o->next)
    if (o->tt == LUA_VTABLE) return 1;
  return 0;
}

static char *script_source; /* the source K_SCRIPT was compiled from */
static size_t script_len;
static void *last_request, *last_reply;

/* Asked once the host has read a call's reply: 1 when the instance is as it
 * was before the call, 0 when it must not be used again. */
ALTERNERA_EXPORT("alternera_reset") int32_t alternera_reset(void) {
  lua_State *L = alt_L;
  /* A refused reply is not the allocator's, so this comes before the frees.
   * A refusal the script caught counts too (`alt_any_refused`). */
  if (alternera_refused() || alt_any_refused || finalizer_waits(L)) return 0;
  alternera_mem_free(last_request);
  alternera_mem_free(last_reply);
  last_request = last_reply = NULL;
  lua_settop(L, 0);
  lua_pushcfunction(L, l_restore);
  if (lua_pcall(L, 0, 0, 0) != LUA_OK) return 0;
  /* The next call starts with the room a fresh instance has: only Lua's own
   * allocations would collect what this one left. */
  lua_gc(L, LUA_GCCOLLECT);
  return !alternera_refused() && !alt_any_refused;
}

/* The pre-initialiser's function: the snapshot is taken after it returns. It holds
 * no clock and no random value: math.random's state is set to a constant
 * here and seeded from WASI's random source in each call (alt_begin). The
 * full collection drops what compiling the prelude left behind, and makes
 * Lua count its next collection from what is live. */
ALTERNERA_EXPORT("alternera_preinit") void alternera_preinit(void) {
  alt_preinitialising = 1;
  if (alt_setup() != 0) __builtin_trap();
  lua_State *L = alt_L;
  push_reg(L, K_RANDOMSEED);
  lua_pushinteger(L, 0);
  lua_pushinteger(L, 0);
  lua_call(L, 2, 0);
  note_pristine(L);
  lua_settop(L, 0);
  lua_gc(L, LUA_GCCOLLECT);
  alt_preinitialising = 0;
  alternera_written_tables = 1; /* in scripts, not in the prelude */
  clear_stack();
}

static int64_t alt_script_error(const char *message, const char *line) {
  return alternera_reply(ALTERNERA_SCRIPT_ERROR, 0, alternera_str(message), alternera_str(line),
                         alternera_none, alternera_none);
}

/* A load error, "script:N: message", as its line and its message. */
static void split_position(const char *msg, int *line, const char **rest) {
  int at = 0;
  *line = 0;
  *rest = msg ? msg : "error";
  if (!msg) return;
  if (sscanf(msg, "script:%d: %n", line, &at) == 1 && at > 0)
    *rest = msg + at;
  else
    *line = 0;
  if (!*rest) *rest = "error";
}

static alternera_bytes field(lua_State *L, int idx) {
  alternera_bytes out = alternera_none;
  if (lua_type(L, idx) == LUA_TSTRING) out.ptr = lua_tolstring(L, idx, &out.len);
  return out;
}

/* Remembers the compiled script at `chunk` for the instance's next call. Its
 * locals are made anew in each run, and `l_restore` puts its _ENV back. */
static void keep_script(lua_State *L, int chunk, alternera_bytes source) {
  free(script_source);
  script_source = malloc(source.len + 1);
  if (!script_source) return;
  if (source.len) memcpy(script_source, source.ptr, source.len);
  script_len = source.len;
  lua_pushvalue(L, chunk);
  lua_setfield(L, LUA_REGISTRYINDEX, K_SCRIPT);
}

/* The script compiled, pushed; 0, or -1 with the reply that says why not. */
static int load_script(lua_State *L, alternera_bytes source, int64_t *failed) {
  if (script_source && script_len == source.len &&
      memcmp(script_source, source.ptr, script_len) == 0) {
    push_reg(L, K_SCRIPT);
    return 0;
  }
  int loaded = luaL_loadbufferx(L, source.ptr ? source.ptr : "", source.len, "=script", "t");
  if (loaded != LUA_OK) {
    if (loaded == LUA_ERRMEM) alternera_note_refused();
    int line;
    const char *rest;
    split_position(lua_tostring(L, -1), &line, &rest);
    char number[16] = "";
    if (line > 0) snprintf(number, sizeof number, "%d", line);
    *failed = alt_script_error(rest, number);
    return -1;
  }
  keep_script(L, lua_gettop(L), source);
  return 0;
}

/* Calls the prelude's entry point below its `args` arguments; the reply's
 * six values are on the stack from *base + 1. 0, or -1 with the reply. */
static int call_api(lua_State *L, int args, int *base, int64_t *failed) {
  int status = lua_pcall(L, args, 6, 0);
  if (status != LUA_OK) {
    if (status == LUA_ERRMEM) alternera_note_refused();
    const char *message = lua_tostring(L, -1);
    *failed = alt_script_error(message ? message : "the script's result could not be read", "");
    return -1;
  }
  *base = lua_gettop(L) - 6;
  return 0;
}

static int64_t api_reply(lua_State *L, int base) {
  int status = (int)lua_tointeger(L, base + 1);
  int flags = (int)lua_tointeger(L, base + 2);
  return alternera_reply(status, flags, field(L, base + 3), field(L, base + 4),
                         field(L, base + 5), field(L, base + 6));
}

static void push_bytes(lua_State *L, alternera_bytes b) {
  lua_pushlstring(L, b.ptr ? b.ptr : "", b.len);
}

static int64_t run_script(int32_t ptr, int32_t len) {
  lua_State *L = alt_L;
  alt_begin();

  alternera_request request;
  if (alternera_parse_request((const char *)(uintptr_t)ptr, (size_t)len, &request) != 0)
    return alt_script_error("bad request frame", "");

  lua_settop(L, 0);
  int64_t failed;
  int base;
  if (load_script(L, request.source, &failed)) return failed;
  int chunk = lua_gettop(L);

  push_reg(L, K_API);
  lua_getfield(L, -1, "run");
  lua_pushvalue(L, chunk);
  push_bytes(L, request.env);
  if (call_api(L, 2, &base, &failed)) return failed;
  return api_reply(L, base);
}

ALTERNERA_EXPORT("alternera_run") int64_t alternera_run(int32_t ptr, int32_t len) {
  int64_t reply = run_script(ptr, len);
  last_request = (void *)(uintptr_t)ptr;
  last_reply = (void *)(uintptr_t)((uint64_t)reply >> 32);
  return reply;
}

static int64_t run_batch(int32_t ptr, int32_t len) {
  lua_State *L = alt_L;
  alternera_records_request request;
  if (alternera_parse_records((const char *)(uintptr_t)ptr, (size_t)len, &request) != 0)
    return alt_script_error("bad records frame", "");

  batch.at = request.text.ptr;
  batch.end = request.text.ptr + request.text.len;
  batch.started = request.started;
  batch.flags = 0;
  batch.records = batch.left_out = 0;
  alternera_setup_begin(&request);
  alt_begin();

  lua_settop(L, 0);
  int64_t failed;
  int base;
  if (load_script(L, request.source, &failed)) return failed;
  int chunk = lua_gettop(L);

  push_reg(L, K_API);
  lua_getfield(L, -1, "records");
  lua_pushvalue(L, chunk);
  push_bytes(L, request.env);
  lua_pushinteger(L, request.phase);
  push_bytes(L, request.head);
  push_bytes(L, request.tail);
  push_bytes(L, request.stats);
  if (call_api(L, 6, &base, &failed)) return failed;
  if (lua_tointeger(L, base + 1) != ALTERNERA_BATCH) return api_reply(L, base);

  alternera_bytes out = {batch.out.p, batch.out.n};
  if (request.phase != ALTERNERA_PHASE_EACH) out = field(L, base + 3);
  return alternera_batch_reply(batch.flags, out, (size_t)(batch.at - request.text.ptr),
                               batch.records, batch.left_out);
}

ALTERNERA_EXPORT("alternera_records") int64_t alternera_records(int32_t ptr, int32_t len) {
  int64_t reply = run_batch(ptr, len);
  buf_free(&batch.out);
  memset(&batch, 0, sizeof batch);
  alternera_records_free();
  last_request = (void *)(uintptr_t)ptr;
  last_reply = (void *)(uintptr_t)((uint64_t)reply >> 32);
  return reply;
}

ALTERNERA_EXPORT("alternera_check") int64_t alternera_check(int32_t ptr, int32_t len) {
  /* Compiling needs no library and no prelude: a bare state. */
  lua_State *L = lua_newstate(l_alloc, NULL);
  if (!L) return 0;
  lua_atpanic(L, l_panic);
  if (luaL_loadbufferx(L, (const char *)(uintptr_t)ptr, (size_t)len, "=script", "t") == LUA_OK)
    return alternera_no_problems();

  int line;
  const char *rest;
  split_position(lua_tostring(L, -1), &line, &rest);
  buf_t b = {0};
  buf_add(&b, "[{", 2);
  if (line > 0) {
    char number[32];
    int n = snprintf(number, sizeof number, "\"line\":%d,", line);
    buf_add(&b, number, (size_t)n);
  }
  buf_add(&b, "\"message\":", 10);
  enc_text(&b, rest, strlen(rest));
  buf_add(&b, "}]", 2);
  if (b.failed) {
    buf_free(&b);
    return 0;
  }
  return alternera_pack(b.p, b.n);
}
