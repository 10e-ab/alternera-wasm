defmodule Alternera.PluginWasmFramework.PortMissingFileTest do
  @moduledoc """
  A compiled module's file removed from under the node (a cleaner of the
  temporary directory) is compiled again on its next use, and the host
  processes that start meanwhile start without it: they never fail their
  start, which five times in a row would take the runtime down for every
  module.

  Serial: it drains the node's pool and removes a shipped module's file.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool
  alias Alternera.PluginWasmFramework.UploadedModules

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built"
  end

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)
  @limits %{timeout_ms: 5_000, memory_bytes: 32 * 1_048_576}

  setup do
    on_exit(fn ->
      Pool.drain()
      Pool.warm()
    end)
  end

  defp run(prepared) do
    {:ok, frame} = Frame.request("return hi", %{})
    Port.call(prepared, "alternera_run", frame, @limits, Runtime.no_host())
  end

  test "a shipped module whose file is gone is compiled again" do
    {:ok, module} = Modules.load(@wasm_path, Port)
    File.rm!(module.prepared.path)

    capture_log(fn ->
      # New processes preload the shipped modules as they start.
      Pool.drain()
      Process.sleep(300)

      {:ok, again} = Modules.load(@wasm_path, Port)
      assert again.prepared.path != module.prepared.path
      assert File.regular?(again.prepared.path)
      assert {{:ok, reply}, _stats, nil} = run(again.prepared)
      assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply)
    end)

    assert Pool.stats().unavailable == nil
  end

  test "a compile after the cache directory is gone makes a new one and compiles" do
    {:ok, gone} = Compiler.dir()
    File.rm_rf!(gone)
    wasm = File.read!(@wasm_path) <> <<0, 6, 5, "fresh">>

    capture_log(fn ->
      assert {:ok, entry} = UploadedModules.compile(wasm, %{}, Port)
      assert {:ok, dir} = Compiler.dir()
      assert dir != gone
      assert Path.dirname(entry.module.prepared.path) == dir
      assert {{:ok, _reply}, _stats, nil} = run(entry.module.prepared)
    end)
  end

  test "an uploaded module whose file is gone is a miss, compiled again" do
    wasm = File.read!(@wasm_path) <> <<0, 6, 5, "again">>
    digest = Modules.digest(wasm)
    {:ok, entry} = UploadedModules.compile(wasm, %{}, Port)
    File.rm!(entry.module.prepared.path)

    capture_log(fn ->
      assert :miss = UploadedModules.lookup(digest, Port)
      {:ok, entry} = UploadedModules.fetch(digest, fn -> {:ok, wasm} end, %{}, Port)
      assert {{:ok, _reply}, _stats, nil} = run(entry.module.prepared)
    end)
  end
end
