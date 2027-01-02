# Contributing

## Running the tests

Each package is a Mix project of its own, with its own tests. Inside this
repository a package names its siblings by path, so they change together.

```bash
cd alternera_plugin_wasm_framework && mix deps.get && mix test
```

The tests run on the port runtime when the host program is built
(`mix alternera.wasm_host` in the framework) and on wasmex when it is not;
`ALTERNERA_WASM_RUNTIME=port` or `=wasmex` names one. CI runs both.

## Toolchains

Nothing here needs a WebAssembly toolchain to build or test: every module is
committed with its SHA-256. Rebuilding one does:

- the host program: Rust 1.100.0 (`rust-toolchain.toml` in its crate);
- the example modules (`alternera_plugin_wasm_module/guest/*/build.sh`) and
  the test module (`alternera_plugin_wasm_module/test/guest/params/build.sh`):
  Rust 1.100.0 with the `wasm32-wasip1` target. Their builds are
  byte-identical on any Apple-silicon Mac (cargo hashes the host's triple
  into the module's symbols, so another platform builds an equivalent
  module with other bytes), and CI rebuilds them there and compares;
- the JavaScript and Lua 5.4 modules and the framework's C test guest:
  wasi-sdk 34.0, and Wasmtime 51.0.2 to snapshot the two languages (each
  `build.sh` says).

### Upgrading Lua

The Lua in `lua54.wasm` is not stock Lua: `build.sh` applies
`alternera_plugin_lua54/guest/lua-written-names.patch` to the sources, about
150 added lines that make a table keep the names it is written with. Its
first lines say what it changes, and the internals chapter how it works. To
move to another Lua release:

1. Change `LUA_VERSION` and `LUA_SHA256` in
   `alternera_plugin_lua54/guest/build.sh` and run it. It stops when a part
   of the patch no longer fits.
2. Then make the same change in the new sources by hand and write the patch
   again with `diff -ru`, keeping its first lines. Look at the order of the
   instructions in particular: `lopcodes.h`, `lopcodes.c` and `ljumptab.h`
   must list `OP_WRITTEN` in the same place.
3. Run the package's tests. `lua54_written_tables_test.exs` fails when the
   patch has lost its effect. Then run Alternera's
   `test/alternera/plugins/lua54_conformance_test.exs` against the checkout.
4. Update the version in `priv/THIRD_PARTY_NOTICES.txt`, the package's
   `README.md` and its internals chapter.

After a `Cargo.lock` change, run `scripts/rust_third_party_notices.py` and
commit the regenerated `THIRD_PARTY_NOTICES.txt` files; CI runs it with
`--check`.

## Changing these packages with the proxy

A change here often goes with a change to Alternera. Alternera names these
packages by release, and takes them from a checkout of this repository
instead when `ALTERNERA_WASM_PATH` holds its absolute path. From Alternera's
checkout:

```bash
export ALTERNERA_WASM_PATH=/path/to/alternera-wasm
```

```bash
mix deps.get && mix test
```

The tests that run these steps through real pipelines (Lua 5.4 against
Script, uploads, export and import, the load profiles) are in Alternera's
repository: run its suite against a change here before tagging a release.

The internals chapters (`*/docs/internals.adoc`, collected in
`docs/internals.adoc`) describe what the code does: a change to a mechanism
they describe updates them in the same commit. Render check:

```bash
asciidoctor -o /dev/null --failure-level=WARN docs/internals.adoc
```

## Releasing

1. Run Alternera's tests against `main` here (above).
2. Bump `@version` in the four `mix.exs` files and push the tag
   `v<version>`. The release workflow builds the host program for the four
   targets and makes a draft release with the archives and `SHA256SUMS`.
3. `scripts/host_checksums.sh <version>` writes the sums into the
   framework's `priv/native/checksums.term`; commit it to `main`.
4. Publish the draft release, then the packages (below).
5. In Alternera, change the four packages' requirement in
   `config/plugin_packages.exs` and update its `mix.lock` once they are on
   Hex.

## Publishing

A Hex package can depend only on Hex packages, so a published package names
its siblings by version: `ALTERNERA_WASM_PUBLISH=1` switches the path
dependencies to `~> <version>`. The framework goes first:

1. `alternera_plugin_wasm_framework`
2. `alternera_plugin_javascript`, `alternera_plugin_lua54`,
   `alternera_plugin_wasm_module`

Each command below runs from the repository root and fetches the package's
dependencies first: `mix hex.publish` stops with "the dependency is not
available" in a package whose dependencies were never fetched there.

```bash
cd alternera_plugin_wasm_framework && ALTERNERA_WASM_PUBLISH=1 mix deps.get && ALTERNERA_WASM_PUBLISH=1 mix hex.publish
```

Once the framework is on Hex, publish the three plugins. Each fetches the
framework from Hex: with `ALTERNERA_WASM_PUBLISH=1` it is a Hex dependency,
which a checkout that has only built it by path does not have yet.

```bash
cd alternera_plugin_javascript && ALTERNERA_WASM_PUBLISH=1 mix deps.get && ALTERNERA_WASM_PUBLISH=1 mix hex.publish
```

```bash
cd alternera_plugin_lua54 && ALTERNERA_WASM_PUBLISH=1 mix deps.get && ALTERNERA_WASM_PUBLISH=1 mix hex.publish
```

```bash
cd alternera_plugin_wasm_module && ALTERNERA_WASM_PUBLISH=1 mix deps.get && ALTERNERA_WASM_PUBLISH=1 mix hex.publish
```
