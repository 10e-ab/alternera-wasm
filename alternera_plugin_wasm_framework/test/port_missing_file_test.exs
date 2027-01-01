defmodule Alternera.PluginWasmFramework.PortMissingFileTest do
  @moduledoc """
  A compiled module's file removed from under the node (a cleaner of the
  temporary directory) is compiled again by the first call whose process
  has yet to load it, and that call runs. No call before it looks for the
  file: a process that has the module runs it without. The host
  processes that start meanwhile start without it: they never fail their
  start, which five times in a row would take the runtime down for every
  module.

  Serial: it drains the node's pool and removes a shipped module's file.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Language
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool
  alias Alternera.PluginWasmFramework.TestLanguage
  alias Alternera.PluginWasmFramework.UploadedModules

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built"
  end

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)
  @limits %{timeout_ms: 5_000, memory_bytes: 32 * 1_048_576}

  setup do
    on_exit(fn ->
      # The next module's tests may call the shipped module directly, which
      # compiles nothing when its file is gone.
      present(fn -> Modules.load(@wasm_path, Port) end)
      Pool.drain()
      Pool.warm()
    end)
  end

  # The module `load` answers, its file there: another test may have removed
  # it, or its whole directory, and nobody looks for it until a call needs it.
  defp present(load) do
    {:ok, module} = load.()

    if File.regular?(module.prepared.path) do
      module
    else
      Pool.note_gone(module.prepared.path)
      {:ok, module} = load.()
      module
    end
  end

  # No process left and none starting: one still starting may have loaded the
  # module before its file went. The next call starts the only one.
  defp empty_pool(tries \\ 500) do
    Pool.drain()

    cond do
      match?(%{ports: 0, starting: 0}, Pool.stats()) -> :ok
      tries == 0 -> flunk("the pool never emptied: #{inspect(Pool.stats())}")
      true -> Process.sleep(10) && empty_pool(tries - 1)
    end
  end

  # A call as a language step makes one: on the module `load` answers, and
  # on what it answers next when the first is gone.
  defp step(load) do
    {:ok, entry} = load.()
    {:ok, frame} = Frame.request("return hi", %{})
    Modules.call(entry, load, "alternera_run", frame, @limits, Runtime.no_host())
  end

  defp run(prepared) do
    {:ok, frame} = Frame.request("return hi", %{})
    Port.call(prepared, "alternera_run", frame, @limits, Runtime.no_host())
  end

  test "a shipped module whose file is gone is compiled again by the call that needs it" do
    load = fn -> Modules.load(@wasm_path, Port) end
    module = present(load)
    # One process, which loads the module while its file is there.
    empty_pool()
    assert {{:ok, _reply}, _stats, nil} = step(load)
    File.rm!(module.prepared.path)

    log =
      capture_log(fn ->
        # The process that has it needs no file, and nothing is compiled.
        assert {{:ok, _reply}, _stats, nil} = step(load)
        assert {:ok, ^module} = load.()

        # A process started without it does.
        empty_pool()
        assert {{:ok, reply}, _stats, nil} = step(load)
        assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply)

        {:ok, again} = load.()
        assert again.prepared.path != module.prepared.path
        assert File.regular?(again.prepared.path)
      end)

    assert log =~ "is gone"
    assert Pool.stats().unavailable == nil
  end

  # A language step runs on the node's runtime, and only this one has a file.
  if Runtime.impl() != Port, do: @tag(skip: "needs the port runtime")

  test "a step and a save's check run though the file is gone" do
    settings = %{"direction" => "request", "source" => "return hi", "reads_body" => false}
    settings = Map.put(settings, "target", %{"in" => "vars", "name" => "got"})
    context = PluginTest.context(%{phase: :request, side: :request, tenant_id: "gone"})
    request = %{method: "GET", path: "/"}
    step = PluginTest.step!(TestLanguage, settings)

    run = fn ->
      {:cont, _request, %{writes: writes}} =
        PluginTest.run_step(step, :request, request, context)

      assert writes == [{%{in: :vars, name: "got"}, "hi"}]
    end

    run.()

    capture_log(fn ->
      for use <- [
            run,
            fn -> assert Language.check(TestLanguage.language(), "return hi") == :ok end
          ] do
        module = present(fn -> Language.load(TestLanguage.language()) end)
        File.rm!(module.prepared.path)
        empty_pool()
        use.()
        {:ok, again} = Language.load(TestLanguage.language())
        assert again.prepared.path != module.prepared.path
      end
    end)
  end

  test "calls that find the file gone together all run, and it is compiled once" do
    load = fn -> Modules.load(@wasm_path, Port) end
    module = present(load)
    File.rm!(module.prepared.path)
    empty_pool()

    log =
      capture_log(fn ->
        1..12
        |> Enum.map(fn _n -> Task.async(fn -> step(load) end) end)
        |> Enum.each(&assert({{:ok, _reply}, _stats, nil} = Task.await(&1, 10_000)))
      end)

    assert log |> String.split("Compiled language module") |> length() <= 2
  end

  test "a call says the module is gone when it may not compile it again" do
    wasm = File.read!(@wasm_path) <> <<0, 5, 4, "gone">>
    {:ok, prepared} = Port.prepare(wasm)
    File.rm!(prepared.path)

    capture_log(fn ->
      assert Port.available?(prepared)
      assert {{:error, :module_gone}, _stats, nil} = run(prepared)
      refute Port.available?(prepared)
    end)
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

  test "an uploaded module whose file is gone is compiled again by the call that needs it" do
    wasm = File.read!(@wasm_path) <> <<0, 6, 5, "again">>
    digest = Modules.digest(wasm)
    {:ok, entry} = UploadedModules.compile(wasm, %{}, Port)
    File.rm!(entry.module.prepared.path)

    load = fn ->
      with {:ok, entry} <- UploadedModules.fetch(digest, fn -> {:ok, wasm} end, %{}, Port),
           do: {:ok, entry.module}
    end

    capture_log(fn ->
      assert {{:ok, _reply}, _stats, nil} = step(load)
      assert {:ok, again} = load.()
      assert again.prepared.path != entry.module.prepared.path
    end)
  end
end
