defmodule Alternera.PluginWasmFramework.PortTimeLimitTest do
  @moduledoc """
  How `Runtime.Port` ends a guest at its deadline. A shipped module has no
  time checks compiled in: the host closes its memory, and the process goes
  on to serve the next call. A guest stopped in the middle of the runtime's
  own native code, in memory it grew or under a nested call is stopped the
  same way; one that touches no memory costs its process. An uploaded module
  has the checks, which reach that one too.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool
  alias Alternera.PluginWasmFramework.Test.OneHost

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built: #{elem(Binary.available(), 1)}"
  end

  @module Path.expand("fixtures/test_guest.wasm", __DIR__)
  @limits %{timeout_ms: 2_000, memory_bytes: 32 * 1_048_576}
  @again {{:returned, {:raw, "again"}, nil, %{}}, false}

  setup_all do
    {:ok, shipped} = Modules.load(@module, Runtime.Port)
    {:ok, uploaded} = Runtime.Port.prepare(File.read!(@module))
    %{shipped: shipped.prepared, uploaded: uploaded}
  end

  defp call(module, source, limits \\ %{}, host \\ Runtime.no_host()) do
    {:ok, frame} = Frame.request(source, %{})
    Runtime.Port.call(module, "alternera_run", frame, Map.merge(@limits, limits), host)
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  test "only an uploaded module is compiled with time checks", context do
    refute context.shipped.time_checks?
    assert context.uploaded.time_checks?
  end

  for source <- ["loop", "copy", "growloop"], kind <- [:shipped, :uploaded] do
    test "#{source} ends at its time in an #{kind} module, and the process serves on", context do
      host = OneHost.start(context[unquote(kind)], pinned: unquote(kind) == :shipped)

      for _round <- 1..3 do
        {result, ms} =
          timed(fn -> OneHost.run(host, unquote(source), limits: %{timeout_ms: 60}) end)

        assert {:timeout, false} = result
        assert ms in 55..400
        assert @again = OneHost.run(host, "return again")
      end
    end
  end

  test "a shipped and an uploaded module run in one process", context do
    host = OneHost.start(context.shipped)
    other = %{context.uploaded | raw: :crypto.hash(:sha256, "another")}
    :ok = Runtime.Port.Protocol.load_into(host.port, other, false)

    for module <- [context.shipped, other, context.shipped] do
      host = %{host | module: module}
      assert {:timeout, false} = OneHost.run(host, "loop", limits: %{timeout_ms: 40})
      assert @again = OneHost.run(host, "return again")
    end
  end

  test "a kept instance is stopped at its time and not used again", %{shipped: shipped} do
    host = OneHost.start(shipped)
    assert {_reply, false} = OneHost.run(host, "keep nothing", label: :step)
    assert {:timeout, true} = OneHost.run(host, "copy", label: :step, limits: %{timeout_ms: 40})
    assert @again = OneHost.run(host, "return again", label: :step)
  end

  test "a guest stopped after refused growths leaves its memory open for the next", context do
    host = OneHost.start(context.shipped)

    for _round <- 1..3 do
      limits = %{timeout_ms: 1, memory_bytes: 12 * 1_048_576}
      OneHost.run(host, "growloop", limits: limits)
      OneHost.run(host, "grow", limits: limits)
      assert @again = OneHost.run(host, "return again")
    end
  end

  test "a trap in time is still a trap", %{shipped: shipped} do
    assert {{:error, {:trap, text}}, _stats, nil} = call(shipped, "trap")
    assert text =~ "unreachable"
  end

  test "an answer written into memory closed meanwhile does not end the process", context do
    host = OneHost.start(context.shipped)

    late = fn _op, _arg ->
      Process.sleep(80)
      ~s(["late"])
    end

    assert {:timeout, false} =
             OneHost.run(host, "host kit.op []", limits: %{timeout_ms: 30}, answer: late)

    assert @again = OneHost.run(host, "return again")
  end

  # Longer than the host's last resort for a guest that runs on past its
  # deadline, which this one does not: it waited. Writing a body this size into
  # its memory outlasts several looks at the clock.
  test "bytes that come seconds past the deadline end the call, not the process", context do
    late = [
      body: String.duplicate("late", 12_000_000),
      body_after: 5_200,
      limits: %{timeout_ms: 30, memory_bytes: 64 * 1_048_576}
    ]

    for kind <- [:shipped, :uploaded] do
      Task.async(fn ->
        host = OneHost.start(context[kind], pinned: kind == :shipped)
        {result, false} = OneHost.run(host, "take", late)
        if kind == :shipped, do: assert(result == :timeout)
        assert @again = OneHost.run(host, "return again")
      end)
    end
    |> Task.await_many(20_000)
  end

  test "a nested call out of time leaves the call around it running", %{shipped: shipped} do
    test = self()

    host = %{
      state: nil,
      call: fn "pipeline.call", _arg, state ->
        for source <- ["loop", "copy"] do
          assert {:timeout, _stats, nil} = call(shipped, source, %{timeout_ms: 60})
        end

        send(test, {:rows, Pool.rows(self())})
        {{:ok, ~s(["outer"])}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    {{:ok, reply}, _stats, nil} = call(shipped, "host pipeline.call []", %{}, host)
    assert {:returned, {:json, ["outer"]}, nil, %{}} = Frame.decode_reply(reply)
    assert_received {:rows, [{_port, 1, :lendable}]}
  end

  test "a nested call runs though the time of the call around it is up", %{shipped: shipped} do
    test = self()

    host = %{
      state: nil,
      call: fn "pipeline.call", _arg, state ->
        # The outer guest's memory is closed by now.
        Process.sleep(150)
        send(test, {:inner, call(shipped, "return inner")})
        {{:ok, "[]"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }

    {{:ok, _warm}, _stats, nil} = call(shipped, "return warm")

    assert {:timeout, _stats, nil} =
             call(shipped, "host pipeline.call []", %{timeout_ms: 100}, host)

    assert_received {:inner, {{:ok, reply}, _stats, nil}}
    assert {:returned, {:raw, "inner"}, nil, %{}} = Frame.decode_reply(reply)
  end

  test "a guest that touches no memory costs its process, or is stopped by its checks",
       context do
    log =
      capture_log(fn ->
        {result, ms} =
          timed(fn -> call(context.shipped, "spin", %{timeout_ms: 200, grace_ms: 50}) end)

        assert {:timeout, _stats, nil} = result
        assert ms < 1_000
      end)

    assert log =~ "killing it"
    assert {{:ok, _reply}, _stats, nil} = call(context.shipped, "return again")

    # One without a node to kill it ends itself.
    assert_raise RuntimeError, "the host process exited with status 2", fn ->
      context.shipped
      |> OneHost.start()
      |> OneHost.run("spin", limits: %{timeout_ms: 40})
    end

    host = OneHost.start(context.uploaded, pinned: false)
    assert {:timeout, false} = OneHost.run(host, "spin", limits: %{timeout_ms: 40})
    assert @again = OneHost.run(host, "return again")
  end
end
