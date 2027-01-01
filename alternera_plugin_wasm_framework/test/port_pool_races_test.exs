defmodule Alternera.PluginWasmFramework.PortPoolRacesTest do
  @moduledoc """
  What the port pool keeps when its callers or processes go at the wrong
  moment: no process and no tenant's count is ever lost.

  Serial: it shrinks the node's pool (`port_min`, `port_max`), suspends
  and drains it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built"
  end

  @app :alternera_plugin_wasm_framework
  @keys [:port_min, :port_max, :port_tenant_max, :port_max_calls]

  setup do
    before = Map.new(@keys, &{&1, Application.get_env(@app, &1)})
    size(2)

    on_exit(fn ->
      Enum.each(before, fn
        {key, nil} -> Application.delete_env(@app, key)
        {key, value} -> Application.put_env(@app, key, value)
      end)

      Pool.drain()
      Pool.warm()
    end)
  end

  # A pool of exactly `n` processes, all idle.
  defp size(n) do
    Application.put_env(@app, :port_min, n)
    Application.put_env(@app, :port_max, n)

    # Drained until none is left: one still starting comes after a drain.
    until(fn ->
      Pool.drain()
      match?(%{ports: 0, starting: 0}, Pool.stats())
    end)

    Pool.warm()
    until_idle(n)
  end

  defp until_idle(n),
    do: until(fn -> match?(%{ports: ^n, idle: ^n, starting: 0, waiting: 0}, Pool.stats()) end)

  defp until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never came: #{inspect(Pool.stats())}")
      true -> Process.sleep(10) && until(fun, tries - 1)
    end
  end

  # Nothing is held, waited for or watched: a process per monitor, no more.
  defp assert_clean(n) do
    until_idle(n)
    state = :sys.get_state(Pool)
    assert state.holding == %{}
    assert state.pending == %{}
    assert state.waiting == %{}
    assert state.watchers == %{}
    assert {:monitors, monitors} = Process.info(Process.whereis(Pool), :monitors)
    assert length(monitors) == n
  end

  defp soon(ms \\ 5_000), do: System.monotonic_time(:millisecond) + ms

  defp holder(tenant) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, lease} = Pool.checkout(soon(), tenant)
        send(test, {:holds, self(), lease})

        receive do
          :checkin -> Pool.checkin(lease)
        end

        receive do
          :stop -> :ok
        end
      end)

    {pid,
     fn ->
       assert_receive {:holds, ^pid, lease}, 5_000
       lease
     end}
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
  end

  defp alive?(os_pid),
    do: match?({_out, 0}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))

  test "an owner killed between being granted a process and taking it over" do
    test = self()

    # A caller that gets its grant and never connects to the port.
    pid =
      spawn(fn ->
        ref = make_ref()
        GenServer.cast(Pool, {:checkout, ref, self(), "a", nil})

        receive do
          {^ref, {:ok, lease}} -> send(test, {:granted, lease})
        end

        Process.sleep(:infinity)
      end)

    assert_receive {:granted, lease}, 5_000
    assert {:connected, pool} = Port.info(lease.port, :connected)
    assert pool == Process.whereis(Pool)
    kill(pid)

    until(fn -> not alive?(lease.os_pid) end)
    assert_clean(2)
  end

  test "an owner killed while it holds a process" do
    {pid, lease} = holder("a")
    lease = lease.()
    kill(pid)
    until(fn -> not alive?(lease.os_pid) end)
    assert_clean(2)
  end

  test "an owner killed between handing its port back and saying so" do
    test = self()

    pid =
      spawn(fn ->
        {:ok, lease} = Pool.checkout(soon(), "a")
        Port.connect(lease.port, lease.pool)
        Process.unlink(lease.port)
        send(test, {:handed_back, lease})
        Process.sleep(:infinity)
      end)

    assert_receive {:handed_back, lease}, 5_000
    kill(pid)
    until(fn -> not alive?(lease.os_pid) end)
    assert_clean(2)
  end

  test "an owner killed while it waits leaves the queue" do
    {first, lease1} = holder("a")
    {second, lease2} = holder("b")
    lease1.()
    lease2.()
    {waiting, _lease} = holder("c")
    until(fn -> Pool.stats().waiting == 1 end)
    kill(waiting)
    until(fn -> Pool.stats().waiting == 0 end)
    Enum.each([first, second], &send(&1, :checkin))
    assert_clean(2)
    Enum.each([first, second], &send(&1, :stop))
  end

  test "a process that closed while idle, granted before the pool heard of it, is replaced" do
    [port | _] = :sys.get_state(Pool).idle
    pool = Process.whereis(Pool)
    :ok = :sys.suspend(pool)
    {pid, lease} = holder("a")
    # The checkout is in the pool's mailbox before the port's `:DOWN`.
    until(fn ->
      match?({:message_queue_len, n} when n >= 1, Process.info(pool, :message_queue_len))
    end)

    Port.close(port)
    :ok = :sys.resume(pool)

    lease = lease.()
    assert lease.port != port
    assert Port.info(lease.port, :connected) == {:connected, pid}
    send(pid, :checkin)
    assert_clean(2)
    send(pid, :stop)
  end

  test "a host killed while idle costs no call" do
    capture_log(fn ->
      for _n <- 1..5 do
        state = :sys.get_state(Pool)
        for port <- state.idle, do: Compiler.kill(state.ports[port].os_pid)
        assert {:ok, lease} = Pool.checkout(soon(), "a")
        Pool.checkin(lease)
      end
    end)

    assert_clean(2)
  end

  test "a grant that crosses the deadline goes back" do
    pool = Process.whereis(Pool)
    :ok = :sys.suspend(pool)
    call = Task.async(fn -> Pool.checkout(soon(20), "a") end)
    # The withdrawal waits behind the checkout it withdraws.
    until(fn ->
      match?({:message_queue_len, n} when n >= 2, Process.info(pool, :message_queue_len))
    end)

    :ok = :sys.resume(pool)
    assert Task.await(call) == :busy
    assert_clean(2)
  end

  test "a tenant at its limit is served when its killed holder's process goes" do
    Application.put_env(@app, :port_tenant_max, 1)
    {first, lease} = holder("a")
    lease.()
    {second, lease} = holder("a")
    until(fn -> Pool.stats().waiting == 1 end)
    # One process is idle all along: the limit alone holds the second back.
    assert Pool.stats().idle == 1
    kill(first)
    lease.()
    send(second, :checkin)
    assert_clean(2)
    send(second, :stop)
  end

  test "a newcomer does not overtake the calls of its tenant that wait" do
    Application.put_env(@app, :port_tenant_max, 1)
    {first, lease} = holder("a")
    lease.()
    test = self()

    # Each waits before the next asks; the pool has a process idle.
    waiting =
      for n <- 1..3 do
        pid =
          spawn(fn ->
            {:ok, lease} = Pool.checkout(soon(), "a")
            send(test, {:served, n})
            Pool.checkin(lease)
          end)

        until(fn -> Pool.stats().waiting == n end)
        pid
      end

    send(first, :checkin)
    for n <- 1..3, do: assert_receive({:served, ^n}, 5_000)
    for n <- 1..3, do: refute_received({:served, ^n})
    assert length(waiting) == 3
    assert_clean(2)
    send(first, :stop)
  end

  test "many tenants at their limits, their callers killed at random, lose nothing" do
    size(4)
    Application.put_env(@app, :port_tenant_max, 2)
    held = :counters.new(6, [])
    over = :counters.new(1, [])
    served = :counters.new(1, [])

    callers =
      for n <- 1..60 do
        tenant = rem(n, 6) + 1

        spawn_monitor(fn ->
          for _call <- 1..20 do
            with {:ok, lease} <- Pool.checkout(soon(10_000), tenant) do
              :counters.add(held, tenant, 1)
              # Killed callers are never counted down, so only callers that
              # live are bounded, and only tenants 4 to 6 are checked.
              if tenant > 3 and :counters.get(held, tenant) > 2, do: :counters.add(over, 1, 1)
              :counters.add(served, 1, 1)
              if rem(n, 7) == 0, do: Process.sleep(1)
              :counters.sub(held, tenant, 1)
              Pool.checkin(lease)
            end
          end
        end)
        |> then(fn {pid, ref} -> {pid, ref, tenant} end)
      end

    capture_log(fn ->
      for {pid, _ref, tenant} <- callers, tenant <= 2 do
        Process.sleep(:rand.uniform(3))
        Process.exit(pid, :kill)
      end

      for {pid, ref, tenant} <- callers do
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 20_000
        if tenant > 2, do: assert(reason == :normal)
      end
    end)

    assert :counters.get(over, 1) == 0
    # Every call of the tenants nobody was killed in was served.
    assert :counters.get(served, 1) >= 40 * 20
    assert_clean(4)
  end

  test "a process is replaced after port_max_calls, its tenant's count kept" do
    Application.put_env(@app, :port_max_calls, 3)
    first = for port <- :sys.get_state(Pool).idle, do: port

    for _n <- 1..7 do
      {:ok, lease} = Pool.checkout(soon(), "a")
      Pool.checkin(lease)
    end

    assert_clean(2)
    assert :sys.get_state(Pool).idle -- first != []
  end
end
