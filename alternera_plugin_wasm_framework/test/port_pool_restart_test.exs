defmodule Alternera.PluginWasmFramework.PortPoolRestartTest do
  @moduledoc """
  A pool that crashes while calls hold its processes leaves none of them
  behind, whether the call ends or its process dies.
  """
  # async: false: it kills the node's one pool, which every port test uses.
  use ExUnit.Case, async: false

  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built: #{elem(Binary.available(), 1)}"
  end

  defp holder do
    test = self()

    pid =
      spawn(fn ->
        {:ok, lease} = Pool.checkout(System.monotonic_time(:millisecond) + 10_000)
        send(test, {:lease, self(), lease})

        receive do
          :checkin -> send(test, {:checked_in, Pool.checkin(lease)})
        end
      end)

    assert_receive {:lease, ^pid, lease}, 10_000
    {pid, lease.port}
  end

  defp restart_pool do
    pool = Process.whereis(Pool)
    ref = Process.monitor(pool)
    Process.exit(pool, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    eventually(fn ->
      Process.whereis(Pool) not in [nil, pool] and :ets.info(Pool.table()) != :undefined
    end)

    # Answered once `init/1` is done.
    Pool.stats()
  end

  defp eventually(check, left \\ 300) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("still not so after three seconds")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end

  test "a held process is closed when its call ends, or its holder dies" do
    {ends, ends_port} = holder()
    {dies, dies_port} = holder()
    restart_pool()

    assert Port.info(ends_port) != nil
    assert Port.info(dies_port) != nil

    send(ends, :checkin)
    assert_receive {:checked_in, :ok}
    assert Port.info(ends_port) == nil

    Process.exit(dies, :kill)
    eventually(fn -> Port.info(dies_port) == nil end)
  end

  test "a process granted as the pool went, not yet taken over, is closed" do
    ref = make_ref()
    deadline = System.monotonic_time(:millisecond) + 10_000
    GenServer.cast(Pool, {:checkout, ref, self(), nil, nil})
    assert_receive {^ref, {:ok, lease}}, 10_000
    # Through the supervisor: it gives up at its fourth crash in five
    # seconds, and other tests crash its children too.
    supervisor = Alternera.PluginWasmFramework.Application
    :ok = Supervisor.terminate_child(supervisor, Pool)
    {:ok, _pool} = Supervisor.restart_child(supervisor, Pool)

    eventually(fn -> Port.info(lease.port) == nil end)
    # The caller's connect fails then, and it asks the new pool.
    assert {:ok, other} = Pool.checkout(deadline)
    assert Pool.checkin(other) == :ok
    assert Port.info(other.port) != nil
  end
end
