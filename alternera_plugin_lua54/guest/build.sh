#!/usr/bin/env bash
# Builds the Lua 5.4 step's module, priv/lua54.wasm, from lua54_guest.c and
# prelude.lua beside this script, the Lua 5.4.7 sources with
# lua-written-names.patch (tables that keep the names they are written with)
# and the framework's guest interface header. The built file is committed with its
# checksum, so a build of the proxy, CI and the image need no WebAssembly
# toolchain; rerun this after changing the guest, the prelude or the header,
# and commit the module with them.
#
#   WASI_SDK=/path/to/wasi-sdk-34.0-arm64-macos WASMTIME=/path/to/wasmtime guest/build.sh
#
# Pinned, and any other version is refused, so the same sources give the
# same module:
#
#   wasi-sdk 34.0  https://github.com/WebAssembly/wasi-sdk/releases/tag/wasi-sdk-34
#   Wasmtime 51.0.2  https://github.com/bytecodealliance/wasmtime/releases/tag/v51.0.2
#                  its `wasmtime wizer` takes the snapshot; the version the
#                  host program runs the modules with
#   Lua 5.4.7      fetched by this script and checked against LUA_SHA256
#                  below (LUA_TARBALL names a copy already on disk instead)
#
# The module is pre-initialised: `wasmtime wizer` runs `alternera_preinit` (the state,
# its libraries and the prelude) and writes the module with that memory, so
# a call starts from a ready state (docs/internals.adoc). It is given no
# WASI, so a set-up that read a clock or a random source would fail the
# build rather than end up in the snapshot.
#
# Bumping a pinned source? Update priv/THIRD_PARTY_NOTICES.txt with it: it
# names each version and carries its licence text. For Lua, the patch has to
# be carried over too: CONTRIBUTING.md, "Upgrading Lua".
#
# KEEP_UNSTRIPPED=/some/path also writes the module with its function
# names, for reading trap backtraces; never commit that one.
set -euo pipefail

WANT_WASI_SDK="34.0"
WANT_WASMTIME="51.0.2"
LUA_VERSION="5.4.7"
LUA_URL="https://www.lua.org/ftp/lua-${LUA_VERSION}.tar.gz"
LUA_SHA256="9fbf5e28ef86c69858f6d3d34eccc32e911c1a28b4120ff3e84aaa70cfbf1e30"

here="$(cd "$(dirname "$0")" && pwd)"
package="$(cd "$here/.." && pwd)"
framework="$(cd "$package/../alternera_plugin_wasm_framework" && pwd)"
out="$package/priv/lua54.wasm"

if [ -z "${WASI_SDK:-}" ] || [ ! -x "$WASI_SDK/bin/clang" ]; then
  echo "Set WASI_SDK to an unpacked wasi-sdk $WANT_WASI_SDK" >&2
  exit 1
fi
have="$(head -n 1 "$WASI_SDK/VERSION")"
if [ "$have" != "$WANT_WASI_SDK" ]; then
  echo "wasi-sdk $WANT_WASI_SDK is required, $WASI_SDK is $have" >&2
  exit 1
fi

if [ -z "${WASMTIME:-}" ] || [ ! -x "$WASMTIME" ]; then
  echo "Set WASMTIME to the wasmtime $WANT_WASMTIME binary" >&2
  exit 1
fi
have="$("$WASMTIME" --version | cut -d ' ' -f 2)"
if [ "$have" != "$WANT_WASMTIME" ]; then
  echo "wasmtime $WANT_WASMTIME is required, $WASMTIME is $have" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tarball="${LUA_TARBALL:-$work/lua.tar.gz}"
if [ ! -f "$tarball" ]; then
  curl --fail --silent --show-error --location --output "$tarball" "$LUA_URL"
fi
got="$(shasum -a 256 "$tarball" | cut -d ' ' -f 1)"
if [ "$got" != "$LUA_SHA256" ]; then
  echo "$tarball is not Lua $LUA_VERSION: SHA-256 $got, want $LUA_SHA256" >&2
  exit 1
fi
tar -xzf "$tarball" -C "$work"
patch -s -F 0 -p1 -d "$work/lua-$LUA_VERSION" < "$here/lua-written-names.patch"
lua="$work/lua-$LUA_VERSION/src"

# A reactor (no main; _initialize sets up the C library), optimised, with a
# 1 MiB shadow stack placed first in memory, so running past it traps
# instead of overwriting data (Lua's own limit on nested C calls,
# LUAI_MAXCCALLS, stops a script well before). Lua's errors are
# setjmp/longjmp, built on WebAssembly's exception handling in its
# standard encoding (the toolchain's default, the legacy one, is refused
# by the runtime). Lua's hash seed is fixed rather than taken from the
# clock; the hash order never shows, since pairs walks keys in a sorted
# order of its own. No debug information and no paths of the machine the
# build ran on.
cflags=(
  --target=wasm32-wasip1
  -O2
  -std=gnu23
  -mexec-model=reactor
  -fwasm-exceptions
  -mllvm -wasm-enable-sjlj
  -mllvm -wasm-use-legacy-eh=false
  -DNDEBUG
  -D_WASI_EMULATED_SIGNAL
  -D_WASI_EMULATED_PROCESS_CLOCKS
  "-Dluai_makeseed(L)=0x2545f491u"
  -I"$lua"
  -I"$framework/c_src"
  -I"$here"
  -ffile-prefix-map="$work"=.
  -ffile-prefix-map="$here"=.
  -ffile-prefix-map="$framework"=.
  -Wno-embedded-directive
)
ldflags=(
  -Wl,-z,stack-size=1048576
  -Wl,--stack-first
  -lsetjmp
  -lwasi-emulated-signal
)
# The core and the libraries the step opens: base, string, table, math and
# utf8. No io, os, package, debug or coroutine.
sources=("$here/lua54_guest.c")
for f in lapi lcode lctype ldebug ldo ldump lfunc lgc llex lmem lobject lopcodes lparser \
  lstate lstring ltable ltm lundump lvm lzio lauxlib lbaselib lstrlib ltablib lmathlib lutf8lib; do
  sources+=("$lua/$f.c")
done

"$WASI_SDK/bin/clang" "${cflags[@]}" "${sources[@]}" "${ldflags[@]}" -Wl,--strip-all -o "$work/raw.wasm"
snapshot=("$WASMTIME" wizer -S cli=n -W unknown-imports-trap=y --init-func alternera_preinit)
"${snapshot[@]}" -o "$out" "$work/raw.wasm"

if [ -n "${KEEP_UNSTRIPPED:-}" ]; then
  "$WASI_SDK/bin/clang" "${cflags[@]}" "${sources[@]}" "${ldflags[@]}" -o "$work/named.wasm"
  "${snapshot[@]}" -o "$KEEP_UNSTRIPPED" "$work/named.wasm"
fi

shasum -a 256 "$out" | sed "s|  .*|  lua54.wasm|" > "$out.sha256"
cat "$out.sha256"
