# Alternera WebAssembly plugins

Pipeline steps for [Alternera](https://github.com/10e-ab/alternera) that run
code in WebAssembly: nothing of one call reaches the next, and each has a
memory limit, a time limit and only the host calls the step allows.

| Package | What it is |
|---|---|
| [`alternera_plugin_wasm_framework`](alternera_plugin_wasm_framework) | The runtime, the step, the editor and the guest interface every language step shares. Holds no plugin. |
| [`alternera_plugin_javascript`](alternera_plugin_javascript) | The JavaScript step (QuickJS). |
| [`alternera_plugin_lua54`](alternera_plugin_lua54) | The Lua 5.4 step, with Script's API. Its Lua carries [a small patch of ours](alternera_plugin_lua54/guest/lua-written-names.patch). |
| [`alternera_plugin_wasm_module`](alternera_plugin_wasm_module) | A step that runs a module a tenant uploads. |

They are built on the plugin SDK,
[alternera-sdk](https://github.com/10e-ab/alternera-sdk), and call nothing of
the proxy.

## The host program

The framework runs guests on one of two runtimes. The default is
`alternera_wasm_host`, a Rust program on Wasmtime
(`alternera_plugin_wasm_framework/native/alternera_wasm_host`) that the node
runs as a pool of OS processes, so a fault in a guest costs a process, never
the node. The other is [wasmex](https://hex.pm/packages/wasmex), inside the
node; a node without the host program falls back to it with a warning.

```bash
mix alternera.wasm_host
```

builds the host program from the package's crate (it needs Rust; the crate
pins its toolchain).

```bash
mix alternera.wasm_host --fetch
```

downloads it instead, from this repository's release of the package's
version, for Linux (x86_64, arm64, glibc 2.35 or newer) and macOS (Apple
silicon, Intel), and checks it against the SHA-256 the package carries.
`mix alternera.wasm_host --check` says whether one is in place.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`). Each package
carries its own `LICENSE` and `NOTICE`, and lists the third-party software it
bundles in its `priv/THIRD_PARTY_NOTICES.txt`. Alternera itself is under the
Elastic License 2.0.
