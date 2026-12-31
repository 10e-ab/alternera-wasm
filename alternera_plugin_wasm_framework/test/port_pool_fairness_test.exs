defmodule Alternera.PluginWasmFramework.PortPoolFairnessTest do
  @moduledoc """
  The port pool shares its processes between tenants: one tenant's
  parked calls (a guest waiting on a host call keeps its process) cannot
  hold every process while another tenant's calls time out.

  Serial: it shrinks the node's pool (`port_min`, `port_max`) and drains it.
  """
  use ExUnit.Case, async: false

  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built"
  end

  @app :alternera_plugin_wasm_framework
  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)

  setup do
    before =
      Map.new([:port_min, :port_max, :port_tenant_max], &{&1, Application.get_env(@app, &1)})

    # The pool is never smaller than port_min, which follows the core count.
    Application.put_env(@app, :port_min, 4)
    Application.put_env(@app, :port_max, 4)
    empty_pool()

    on_exit(fn ->
      Enum.each(before, fn
        {key, nil} -> Application.delete_env(@app, key)
        {key, value} -> Application.put_env(@app, key, value)
      end)

      Pool.drain()
      Pool.warm()
    end)

    {:ok, module} = Modules.load(@wasm_path, Port)
    %{prepared: module.prepared}
  end

  # No process left, none starting (a warm pool may still be starting
  # its minimum when it is drained).
  defp empty_pool(tries \\ 100) do
    Pool.drain()

    case Pool.stats() do
      %{ports: 0, starting: 0} ->
        :ok

      _busy when tries > 0 ->
        Process.sleep(20)
        empty_pool(tries - 1)
    end
  end

  # A call for `tenant` whose guest parks in a host call until it is told
  # to go on.
  defp parked(prepared, tenant) do
    test = self()

    host = %{
      Runtime.no_host()
      | call: fn _op, _arg, state ->
          send(test, {:parked, tenant, self()})

          receive do
            :go -> {{:ok, "[]"}, state}
          end
        end
    }

    Task.async(fn -> call(prepared, "host kit.op []", tenant, 10_000, host) end)
  end

  defp call(prepared, source, tenant, timeout_ms, host \\ Runtime.no_host()) do
    {:ok, frame} = Frame.request(source, %{})
    limits = %{timeout_ms: timeout_ms, memory_bytes: 32 * 1_048_576, tenant: tenant}
    Port.call(prepared, "alternera_run", frame, limits, host)
  end

  defp parked_pid(tenant) do
    assert_receive {:parked, ^tenant, pid}, 5_000
    pid
  end

  test "one tenant's parked calls leave processes for another tenant", %{prepared: prepared} do
    # Tenant a parks as many calls as the pool has processes.
    tasks = for _n <- 1..4, do: parked(prepared, "a")

    parked =
      for _n <- 1..3 do
        assert_receive {:parked, "a", pid}, 5_000
        pid
      end

    # Three of a's calls hold processes; its fourth waits at its own limit.
    refute_receive {:parked, "a", _pid}, 300

    # Tenant b runs at once on the process a may not take.
    assert {{:ok, reply}, _stats, nil} = call(prepared, "return hi", "b", 2_000)
    assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply)

    # a's fourth call runs once one of its own ends.
    send(hd(parked), :go)
    assert_receive {:parked, "a", fourth}, 5_000

    Enum.each(tl(parked) ++ [fourth], &send(&1, :go))
    Enum.each(tasks, &assert({{:ok, _reply}, _stats, nil} = Task.await(&1, 10_000)))
  end

  test "a freed process goes to the tenant holding the fewest", %{prepared: prepared} do
    Application.put_env(@app, :port_tenant_max, 4)
    a_tasks = for _n <- 1..4, do: parked(prepared, "a")
    a_parked = for _n <- 1..4, do: parked_pid("a")

    # Waiting in this order: a's fifth, then b's.
    a_fifth = parked(prepared, "a")
    Process.sleep(100)
    b = parked(prepared, "b")
    Process.sleep(100)

    send(hd(a_parked), :go)
    assert_receive {:parked, "b", b_pid}, 5_000
    refute_receive {:parked, "a", _pid}, 200

    send(b_pid, :go)
    assert_receive {:parked, "a", a_fifth_pid}, 5_000

    Enum.each(tl(a_parked) ++ [a_fifth_pid], &send(&1, :go))
    Enum.each([b, a_fifth | a_tasks], &assert({{:ok, _reply}, _stats, nil} = Task.await(&1)))
  end
end
