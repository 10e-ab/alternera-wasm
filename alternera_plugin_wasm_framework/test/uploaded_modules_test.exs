defmodule Alternera.PluginWasmFramework.UploadedModulesTest do
  # Serial: the cache is the node's one table, and its budget is the
  # application environment.
  use ExUnit.Case, async: false

  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.UploadedModules

  defmodule Prepared do
    @moduledoc false
    def prepare(wasm), do: {:ok, {:prepared, byte_size(wasm)}}
  end

  defmodule Slow do
    @moduledoc false
    def prepare(wasm) do
      Process.sleep(300)
      {:ok, {:prepared, byte_size(wasm)}}
    end
  end

  # Long, for a module tagged "long": another compile must not wait on it.
  defmodule Long do
    @moduledoc false
    def prepare(wasm) do
      if :binary.match(wasm, "long") != :nomatch, do: Process.sleep(2_000)
      {:ok, {:prepared, byte_size(wasm)}}
    end
  end

  defmodule Crashing do
    @moduledoc false
    def prepare(_wasm), do: raise("the compiler fell over")
  end

  setup do
    UploadedModules.clear()

    on_exit(fn ->
      Application.delete_env(:alternera_plugin_wasm_framework, :uploaded_cache_bytes)
      UploadedModules.clear()
    end)
  end

  # A distinct module of about `pad` bytes.
  defp module(tag, pad) do
    {:ok, wasm} =
      Wasmex.Wat.to_wasm(~s|(module (@custom "pad" "#{String.duplicate(tag, pad)}"))|)

    wasm
  end

  test "the least recently used module goes first when a new one does not fit" do
    [a, b, c] = for tag <- ~w(a b c), do: module(tag, 400)
    Application.put_env(:alternera_plugin_wasm_framework, :uploaded_cache_bytes, 1_000)

    assert {:ok, _} = UploadedModules.compile(a, %{}, Prepared)
    assert {:ok, _} = UploadedModules.compile(b, %{}, Prepared)
    # a is used again, so b is the least recently used.
    assert {:ok, _} = UploadedModules.lookup(Modules.digest(a), Prepared)
    assert {:ok, _} = UploadedModules.compile(c, %{}, Prepared)

    assert {:ok, _} = UploadedModules.lookup(Modules.digest(a), Prepared)
    assert :miss = UploadedModules.lookup(Modules.digest(b), Prepared)
    assert {:ok, _} = UploadedModules.lookup(Modules.digest(c), Prepared)
  end

  test "fetch reads only on a miss, and refuses bytes that do not match the digest" do
    wasm = module("f", 10)
    digest = Modules.digest(wasm)
    test = self()

    read = fn ->
      send(test, :read)
      {:ok, wasm}
    end

    assert {:ok, %{size: size}} = UploadedModules.fetch(digest, read, %{}, Prepared)
    assert size == byte_size(wasm)
    assert_received :read
    assert {:ok, _} = UploadedModules.fetch(digest, read, %{}, Prepared)
    refute_received :read

    assert {:error, "the stored file does not match its digest"} =
             UploadedModules.fetch(
               String.duplicate("0", 64),
               fn -> {:ok, wasm} end,
               %{},
               Prepared
             )
  end

  test "an entry keeps the module's declared parameters" do
    {:ok, wasm} =
      Wasmex.Wat.to_wasm(~s|(module (@custom "alternera.uses" "{\\"pipelines\\": [\\"p\\"]}"))|)

    assert {:ok, %{uses: %{pipelines: ["p"]}}} = UploadedModules.compile(wasm, %{}, Prepared)
  end

  test "an entry another runtime compiled is a miss, and the compile replaces it" do
    wasm = module("r", 10)
    digest = Modules.digest(wasm)
    assert {:ok, %{module: %{runtime: Prepared}}} = UploadedModules.compile(wasm, %{}, Prepared)

    assert :miss = UploadedModules.lookup(digest, Slow)
    assert {:ok, %{module: %{runtime: Slow}}} = UploadedModules.compile(wasm, %{}, Slow)
    assert {:ok, _} = UploadedModules.lookup(digest, Slow)
    assert :miss = UploadedModules.lookup(digest, Prepared)
  end

  test "a caller waits no longer than its wait_ms; the compile still finishes" do
    wasm = module("w", 10)
    started = System.monotonic_time(:millisecond)
    assert :not_ready = UploadedModules.compile(wasm, %{wait_ms: 50}, Slow)
    assert System.monotonic_time(:millisecond) - started < 250

    assert {:ok, _} = UploadedModules.compile(wasm, %{}, Slow)
    assert {:ok, _} = UploadedModules.lookup(Modules.digest(wasm), Slow)
  end

  test "a tenant owns only what it was noted to store" do
    refute UploadedModules.owned?("t1", "d")
    UploadedModules.own("t1", "d")
    assert UploadedModules.owned?("t1", "d")
    refute UploadedModules.owned?("t2", "d")
  end

  test "a long compile does not hold up another module's compile" do
    long = module("long", 10)
    short = module("s", 10)
    waiting = Task.async(fn -> UploadedModules.compile(long, %{tenant_id: "a"}, Long) end)
    Process.sleep(50)

    started = System.monotonic_time(:millisecond)
    assert {:ok, _} = UploadedModules.compile(short, %{tenant_id: "b", wait_ms: 1_000}, Long)
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert {:ok, _} = Task.await(waiting)
  end

  test "two callers of one module share its compile" do
    wasm = module("t", 10)
    tasks = for _n <- 1..3, do: Task.async(fn -> UploadedModules.compile(wasm, %{}, Slow) end)
    assert [{:ok, a}, {:ok, a}, {:ok, a}] = Enum.map(tasks, &Task.await/1)
  end

  test "a compile that crashes is an error, and the node keeps what it knew" do
    UploadedModules.own("t1", "kept")
    assert {:ok, _} = UploadedModules.compile(module("k", 10), %{}, Prepared)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, message} = UploadedModules.compile(module("c", 10), %{}, Crashing)
      assert message =~ "could not be compiled"
    end)

    assert UploadedModules.owned?("t1", "kept")
    assert {:ok, _} = UploadedModules.lookup(Modules.digest(module("k", 10)), Prepared)
  end

  test "the tables outlive a crash of the server" do
    UploadedModules.own("t1", "kept")
    wasm = module("x", 10)
    assert {:ok, _} = UploadedModules.compile(wasm, %{}, Prepared)
    server = Process.whereis(UploadedModules)
    ref = Process.monitor(server)

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, ^server, :killed}
      Process.sleep(100)
    end)

    assert Process.whereis(UploadedModules) not in [nil, server]
    assert UploadedModules.owned?("t1", "kept")
    assert {:ok, _} = UploadedModules.lookup(Modules.digest(wasm), Prepared)
  end
end
