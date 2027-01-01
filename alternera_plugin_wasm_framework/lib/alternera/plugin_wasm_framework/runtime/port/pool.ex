defmodule Alternera.PluginWasmFramework.Runtime.Port.Pool do
  @moduledoc """
  The node's `alternera_wasm_host serve` processes for `Runtime.Port`,
  each an Erlang port running one call at a time.

  ## Checkout and checkin

  `checkout/2` answers a free process within the caller's deadline, and
  the caller makes itself its port's owner (`Port.connect/2`): it then
  reads and writes the port itself, so a call costs one pipe round trip
  and no relay through this server. `checkin/1` hands the port back. A
  caller that waits past its deadline withdraws; a port granted as it gave
  up is checked straight back in. A caller that finds its port closed (the
  process died while idle) asks again, ahead of its tenant's other calls.

  The caller is not linked to the port it holds: writing to a host that
  just died ends the port with `:epipe`, an exit signal that would take
  the caller with it, and the caller may be a client's connection (a step
  that runs inline). The pool monitors each caller from its checkout to
  its checkin instead: when one dies in between (a step's task the runner
  stopped), whether or not it had taken the port over yet, the pool closes
  its port, the OS process reads end of file and exits, and the pool
  starts another.

  Every call on the node asks this one server twice, so what it does for
  a call is small and does not grow with the processes, the calls waiting
  or the calls held, only with the tenants that wait. It never waits for a
  port: one answers `Port.connect/2` only once it is scheduled, which
  under load was the largest part of the server's time.

  A parked guest, one waiting on a `pipeline.call`, keeps its process:
  `port_max` therefore bounds how many language steps are in flight on
  the node, parked ones included, not only how many run. So that one
  tenant's slow or parked calls cannot hold every process while other
  tenants' calls time out, checkout is shared between tenants as the
  slots are (`PluginWasmFramework.Slots`): a free process goes to the
  waiting call whose tenant holds the fewest, then to the one that waited
  longest, and one tenant holds at most `port_tenant_max` processes
  (three quarters of `port_max`, at least one; a call that names no
  tenant counts under `nil`). A tenant's call over that waits for one of
  its own to end, even with processes idle. A nested call
  made while its caller's holder is parked in a `pipeline.call` runs on that
  holder's port (`held_port/0`), so one request holds one process
  whatever its depth.

  ## Lending

  The table holds a row per holder and port, `{{pid, port}, depth,
  state}`: `depth` counts the calls stacked in the OS process (the
  holder's own is 1, each borrow one more), `state` is `:busy` while the
  call at that depth drives the port and `:lendable` while it is parked in
  a host call (`lend/3`). `held_port/0` takes a lendable port by moving
  its row one depth deeper and `:busy` in one ETS operation, so two
  borrowers never share it, and a call up the chain whose guest is
  running is never lent one: it checks out a process of its own. A
  borrower's end (`give_back/3`) moves the row back a depth, and a driver
  leaving its host call takes it back (`reclaim/4`) only at its own
  depth: the host runs the calls as a stack, so a driver waits while a
  borrower deeper still has the port, parked or not (an Async step's task
  that outlives the host call that started it), until its deadline. A
  holder's rows go with its port, so a holder killed mid-call leaves none.

  ## Size and lifecycle

  The pool starts `port_min` processes when warmed (`warm/0`, by the
  application when `Runtime.Port` is the runtime), grows on demand to
  `port_max`, and closes idle processes past `port_min` after
  `port_idle_ms`. A process is replaced after `port_max_calls` calls, and
  when idle with more than `port_max_rss_mib` resident, so a slow leak in
  the host or the engine cannot build up. A process that exits is
  replaced. Starts that fail back off, doubling from 100 ms to 30 s;
  after five in a row the runtime is unavailable, every waiting call and
  every new one fails at once with the reason, and the pool keeps trying
  one start at each backoff, warmed or not, until one succeeds. A
  starter that crashes counts as a failed start.

  Each process says hello (the protocol version must be
  `Alternera.PluginWasmFramework.Runtime.Port.Protocol.version/0`) and
  loads the shipped modules (`preload/1`) before it serves.

  The application env keys, with their defaults: `port_min` (the slot
  limit, `Slots.limit/0`), `port_max` (four times `port_min`, never below it),
  `port_tenant_max` (three quarters of `port_max`, at least one),
  `port_idle_ms` (60,000), `port_max_calls` (100,000), `port_max_rss_mib`
  (512).

  ## Telemetry

    * `[:alternera, :wasm_port, :pool]` every 10 s: `ports`,
      `busy`, `idle`, `waiting`, `rss_bytes` (the processes' resident
      memory together);
    * `[:alternera, :wasm_port, :start]`: `duration_ms` of a
      process's start, hello and preloads;
    * `[:alternera, :wasm_port, :exit]`: a process that exited
      unasked, with `reason` in the metadata.
  """

  use GenServer

  require Logger

  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Protocol
  alias Alternera.PluginWasmFramework.Slots

  @table __MODULE__.Table
  @protocol Protocol.version()
  @tick_ms 10_000
  @hello_timeout_ms 10_000
  # The probe's own bound: the hello's, and room to start and close.
  @probe_timeout_ms @hello_timeout_ms + 5_000
  @backoff_min_ms 100
  @backoff_max_ms 30_000
  @max_failures 5

  @typedoc "A checked-out process: its port and OS pid."
  @type lease :: %{port: port(), os_pid: pos_integer(), pool: pid()}

  ## API

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  A process for the calling process, which becomes its port's owner,
  running for `tenant`, waiting until `deadline` (monotonic ms). `:busy`
  when none came in time; `{:error, reason}` when the runtime is
  unavailable.
  """
  @spec checkout(integer(), term()) :: {:ok, lease()} | :busy | {:error, String.t()}
  def checkout(deadline, tenant \\ nil), do: checkout(deadline, tenant, nil)

  # `closed` is the port a grant just named that had closed while idle: the
  # pool drops it, and this call goes before its tenant's others.
  defp checkout(deadline, tenant, closed) do
    ref = make_ref()
    GenServer.cast(__MODULE__, {:checkout, ref, self(), tenant, closed})

    receive do
      {^ref, {:ok, lease}} ->
        if own(lease.port), do: {:ok, lease}, else: checkout(deadline, tenant, lease.port)

      {^ref, error} ->
        error
    after
      max(deadline - now(), 0) ->
        # Answered after any grant already sent, so the flush finds it.
        # No time limit: the pool never waits on a host, so it answers.
        :ok = GenServer.call(__MODULE__, {:withdraw, ref}, :infinity)

        receive do
          {^ref, {:ok, lease}} -> checkin(lease)
          {^ref, _other} -> :ok
        after
          0 -> :ok
        end

        :busy
    end
  end

  # Makes the calling process the owner of a port granted to it: the caller
  # does this, not the pool, since a port answers a connect only when it is
  # scheduled, and the pool would wait for every one. The link a connect
  # makes goes before anything is written; the pool watches this process.
  defp own(port) do
    Port.connect(port, self())
    Process.unlink(port)
  rescue
    ArgumentError -> false
  end

  @doc "Hands a checked-out process back."
  @spec checkin(lease()) :: :ok
  def checkin(%{port: port, pool: pool}) do
    GenServer.cast(pool, {if(disown(port, pool), do: :checkin, else: :closed), port})
  end

  defp disown(port, pool) do
    Port.connect(port, pool)
    Process.unlink(port)
  rescue
    # The port closed in the call (killed, or the host died); or that pool
    # is gone, and the next one does not know the port.
    ArgumentError ->
      catch_close(port)
      false
  end

  @doc "Notes that the calling process holds `port` for a call, driving it."
  @spec hold(port()) :: :ok
  def hold(port) do
    :ets.insert(@table, {{self(), port}, 1, :busy})
    :ok
  rescue
    # No table while the pool restarts: nothing is lent from a port without
    # a row, and its call goes on.
    ArgumentError -> :ok
  end

  @doc """
  Says that the driver at `depth` of `holder`'s port is parked in a pipeline
  call: a call up the chain may borrow the port for the next depth.
  """
  @spec lend(pid(), port(), pos_integer()) :: :ok
  def lend(holder, port, depth) do
    _ = swap({holder, port}, depth, :busy, depth, :lendable)
    :ok
  end

  @doc """
  Ends a borrow at `depth`: the port goes back to the driver below it,
  still parked in its host call, so lendable again.
  """
  @spec give_back(pid(), port(), pos_integer()) :: :ok
  def give_back(holder, port, depth) do
    key = {holder, port}

    _ =
      swap(key, depth, :busy, depth - 1, :lendable) or
        swap(key, depth, :lendable, depth - 1, :lendable)

    :ok
  end

  @doc """
  Takes `holder`'s port back for the driver at `depth` leaving its host
  call, waiting while a borrower deeper still has it, until `deadline`
  (monotonic ms). Only that depth matches, so a borrower parked in a host
  call of its own is never taken from. `:closed` when the port went
  meanwhile, `:timeout` when a borrower kept it past the deadline.
  """
  @spec reclaim(pid(), port(), pos_integer(), integer()) :: :ok | :closed | :timeout
  def reclaim(holder, port, depth, deadline) do
    cond do
      swap({holder, port}, depth, :lendable, depth, :busy) -> :ok
      Port.info(port) == nil -> :closed
      :ets.lookup(@table, {holder, port}) == [] -> :closed
      now() >= deadline -> :timeout
      true -> Process.sleep(1) && reclaim(holder, port, depth, deadline)
    end
  end

  # One row from `{depth, state}` to `{depth2, state2}` in one operation:
  # true when this process changed it.
  defp swap(key, depth, state, depth2, state2) do
    :ets.select_replace(@table, [{{key, depth, state}, [], [{{{key}, depth2, state2}}]}]) == 1
  end

  @doc "Notes that the calling process no longer holds `port`."
  @spec unhold(port()) :: :ok
  def unhold(port) do
    :ets.delete(@table, {self(), port})
    :ok
  rescue
    # No table while the pool restarts, so no row either.
    ArgumentError -> :ok
  end

  @doc """
  A port to borrow for a nested call: that of the nearest holder up this
  process's chain of callers (itself, then `$callers`) whose driver is
  parked in a host call, taken (`:busy`, one depth deeper) so no other
  caller borrows it meanwhile. Answers the holder, the port and the
  borrow's depth; end it with `give_back/3`. `:none` when no holder up the
  chain is parked, or when a borrow would stack more calls in its process
  than the host holds instances for (`Binary.instances/0`; sibling Async
  tasks, each parked in a host call, stack one deeper each): the call
  checks out a process of its own.
  """
  @spec held_port() :: {:ok, pid(), port(), pos_integer()} | :none
  def held_port do
    deepest = Binary.instances() - 1

    # `$callers` is OTP's own record of who started this process.
    Enum.find_value([self() | Process.get(:"$callers", [])], :none, fn pid ->
      @table
      |> :ets.select([
        {{{pid, :"$1"}, :"$2", :lendable}, [{:"=<", :"$2", deepest}], [{{:"$1", :"$2"}}]}
      ])
      |> Enum.find_value(fn {port, depth} ->
        if swap({pid, port}, depth, :lendable, depth + 1, :busy),
          do: {:ok, pid, port, depth + 1}
      end)
    end)
  end

  @doc false
  # The rows of `pid`'s ports, `{port, depth, state}`, for a test.
  def rows(pid),
    do: :ets.select(@table, [{{{pid, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])

  @doc """
  Says that `module` (`Runtime.Port`) is a shipped language's: every
  process loads it as it starts and keeps it; one already running loads
  it on its first call that needs it.
  """
  @spec preload(struct()) :: :ok
  def preload(module), do: GenServer.call(__MODULE__, {:preload, module})

  @doc "Whether `raw_digest` is a preloaded module's (a call loads it pinned)."
  @spec preloaded?(binary()) :: boolean()
  def preloaded?(raw_digest), do: noted?({:preload, raw_digest})

  @doc "Notes that a compiled module's file is gone (`Runtime.Port.available?/1`)."
  @spec note_gone(Path.t()) :: :ok
  def note_gone(path) do
    :ets.insert(@table, {{:gone, path}, true})
    :ok
  rescue
    # No table while the pool restarts: the next call that misses notes it.
    ArgumentError -> :ok
  end

  @doc "Whether the file was noted gone. A module compiled again has another path."
  @spec gone?(Path.t()) :: boolean()
  def gone?(path), do: noted?({:gone, path})

  defp noted?(key) do
    :ets.member(@table, key)
  rescue
    # No table while the pool restarts, so nothing is noted.
    ArgumentError -> false
  end

  @doc "Starts `port_min` processes and keeps that many from now on."
  @spec warm() :: :ok
  def warm, do: GenServer.cast(__MODULE__, :warm)

  @doc "The pool's counts, for a test or a look."
  @spec stats() :: map()
  def stats, do: GenServer.call(__MODULE__, :stats)

  @doc "Closes every process (a test's clean slate); the pool stays up."
  @spec drain() :: :ok
  def drain, do: GenServer.call(__MODULE__, :drain, 30_000)

  @doc false
  def table, do: @table

  ## Server

  @impl GenServer
  def init(_opts) do
    Process.flag(:trap_exit, true)

    # Every call writes its holder's row (`hold/1`, `unhold/1`): without
    # `write_concurrency` they all queue at the table's one lock, which
    # held the whole node to a third of the calls.
    :ets.new(@table, [
      :named_table,
      :public,
      :ordered_set,
      read_concurrency: true,
      write_concurrency: true
    ])

    Process.send_after(self(), :tick, @tick_ms)
    watch_held()

    # `ports` has an entry per process, `idle` those free, the last used
    # first, and `holding` how many each tenant holds. `waiting` keeps each
    # tenant's waiting calls in a tree by `{0, seq}` for one whose granted
    # port had closed and `{1, seq}` for the rest (`seq` the arrival
    # number), and `pending` each waiting call's tenant, number and monitor:
    # a grant looks at one call per waiting tenant, whatever waits or is
    # held. `watchers` says what each monitored caller waits for or holds.
    {:ok,
     %{
       ports: %{},
       idle: [],
       holding: %{},
       waiting: %{},
       pending: %{},
       seq: 0,
       watchers: %{},
       starting: 0,
       failures: 0,
       unavailable: nil,
       retry: nil,
       preload: %{},
       warm?: false,
       retiring: MapSet.new(),
       starters: MapSet.new()
     }}
  end

  @impl GenServer
  def handle_cast({:checkout, ref, pid, tenant, closed}, state) do
    state = drop_closed(state, closed)

    if state.unavailable do
      send(pid, {ref, {:error, state.unavailable}})
      {:noreply, state}
    else
      rank = if closed, do: 0, else: 1
      state = state |> enqueue(ref, pid, tenant, rank) |> serve_waiting()
      # Served at once, as most are, it leaves the pool's size as it was.
      {:noreply, if(map_size(state.waiting) == 0, do: state, else: grow(state))}
    end
  end

  def handle_cast({:checkin, port}, state) do
    case Map.fetch(state.ports, port) do
      {:ok, entry} ->
        entry = %{entry | calls: entry.calls + 1, idle_since: now()}
        state = release(put_in(state.ports[port], entry), port)

        if entry.calls >= setting(:port_max_calls, 100_000),
          do: {:noreply, state |> retire(port) |> grow()},
          else: {:noreply, serve_waiting(%{state | idle: [port | state.idle]})}

      :error ->
        {:noreply, state}
    end
  end

  # A caller found its port closed as it handed it back. Its tenant may have
  # another at once; the port goes with its monitor's `:DOWN`.
  def handle_cast({:closed, port}, state),
    do: {:noreply, state |> drop_closed(port) |> serve_waiting() |> grow()}

  def handle_cast(:warm, state), do: {:noreply, grow(%{state | warm?: true})}

  @impl GenServer
  def handle_call({:withdraw, ref}, _from, state), do: {:reply, :ok, forget_waiter(state, ref)}

  # Loads nothing here: a load waits on the host, and this server must keep
  # answering checkouts. A process started from now on loads the module as
  # it starts; one already running loads it, pinned, on its first call
  # (`Runtime.Port` answers `not_loaded` with a load).
  def handle_call({:preload, module}, _from, state) do
    :ets.insert(@table, {{:preload, module.raw}, true})
    {:reply, :ok, %{state | preload: Map.put(state.preload, module.raw, module)}}
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      ports: map_size(state.ports),
      idle: length(state.idle),
      busy: map_size(state.ports) - length(state.idle),
      waiting: map_size(state.pending),
      starting: state.starting,
      unavailable: state.unavailable
    }

    {:reply, stats, state}
  end

  def handle_call(:drain, _from, state) do
    state = Enum.reduce(Map.keys(state.ports), %{state | warm?: false}, &retire(&2, &1))
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:started, port, os_pid, ms}, state) do
    monitor = Port.monitor(port)

    entry = %{
      os_pid: os_pid,
      monitor: monitor,
      held: nil,
      calls: 0,
      idle_since: now()
    }

    :telemetry.execute([:alternera, :wasm_port, :start], %{duration_ms: ms}, %{})
    # A start that worked ends the backoff another one's failure began.
    if state.retry, do: Process.cancel_timer(state.retry)

    state = %{
      state
      | ports: Map.put(state.ports, port, entry),
        idle: [port | state.idle],
        starting: state.starting - 1,
        failures: 0,
        unavailable: nil,
        retry: nil
    }

    {:noreply, state |> serve_waiting() |> grow()}
  end

  def handle_info({:start_failed, reason}, state) do
    failures = state.failures + 1
    Logger.error("A WebAssembly host process did not start (#{failures} in a row): #{reason}")
    state = %{state | starting: state.starting - 1, failures: failures}

    state =
      if failures >= @max_failures do
        message =
          "the WebAssembly host is unavailable after #{failures} failed starts: #{reason}"

        state.pending
        |> Map.keys()
        |> Enum.reduce(%{state | unavailable: message}, fn ref, acc ->
          send(acc.pending[ref].pid, {ref, {:error, message}})
          forget_waiter(acc, ref)
        end)
      else
        state
      end

    delay = min(@backoff_min_ms * Integer.pow(2, failures - 1), @backoff_max_ms)
    # Starts that fail together keep one backoff, the latest.
    if state.retry, do: Process.cancel_timer(state.retry)
    {:noreply, %{state | retry: Process.send_after(self(), :retry, delay)}}
  end

  def handle_info(:retry, state), do: {:noreply, grow(%{state | retry: nil}, :retry)}

  def handle_info({:DOWN, _monitor, :port, port, reason}, state) do
    retiring? = MapSet.member?(state.retiring, port)

    # No log line here: a port's monitor says `:normal` however its process
    # ended. An idle one's exit status reached the pool first and was logged
    # (the `:exit_status` clause); a held one's holder logs its call stopping.
    if Map.has_key?(state.ports, port) and not retiring? do
      :telemetry.execute([:alternera, :wasm_port, :exit], %{count: 1}, %{
        reason: reason
      })
    end

    # The rows of a holder that went without `unhold/1` (a step's task
    # the runner killed mid-call; its port was closed for it).
    :ets.match_delete(@table, {{:_, port}, :_, :_})

    state = release(state, port)

    state = %{
      state
      | ports: Map.delete(state.ports, port),
        idle: List.delete(state.idle, port),
        retiring: MapSet.delete(state.retiring, port)
    }

    # A tenant at its limit has room again, maybe for an idle process.
    {:noreply, state |> serve_waiting() |> grow()}
  end

  def handle_info({:DOWN, watcher, :process, _pid, _reason}, state) do
    case state.watchers do
      %{^watcher => {:waiting, ref}} ->
        {:noreply, forget_waiter(state, ref)}

      # A holder that died without handing its port back: in mid-call,
      # before it took the port over, or between handing it back and saying
      # so. Nothing else closes the port, and its `:DOWN` does the rest.
      %{^watcher => {:holding, port}} ->
        catch_close(port)
        {:noreply, state}

      _gone ->
        {:noreply, state}
    end
  end

  # An idle process that exited: its status (the monitor reports it).
  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    unless MapSet.member?(state.retiring, port),
      do: Logger.error("An idle WebAssembly host process exited with status #{status}")

    {:noreply, state}
  end

  def handle_info({port, {:data, frame}}, state) when is_port(port) do
    Logger.error("An idle WebAssembly host process sent #{inspect(frame, limit: 8)}; closing it")
    {:noreply, state |> retire(port) |> grow()}
  end

  # A starter that ended: normally after its `:started` or `:start_failed`;
  # a crash sent neither, so it is a failed start.
  def handle_info({:EXIT, pid, reason}, state) do
    if MapSet.member?(state.starters, pid) do
      state = %{state | starters: MapSet.delete(state.starters, pid)}

      if reason == :normal,
        do: {:noreply, state},
        else: handle_info({:start_failed, "the starter crashed: #{inspect(reason)}"}, state)
    else
      {:noreply, state}
    end
  end

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    rss = rss(state)
    state = state |> reap() |> recycle(rss) |> grow()

    :telemetry.execute(
      [:alternera, :wasm_port, :pool],
      %{
        ports: map_size(state.ports),
        busy: map_size(state.ports) - length(state.idle),
        idle: length(state.idle),
        waiting: map_size(state.pending),
        rss_bytes: rss |> Map.values() |> Enum.sum()
      },
      %{}
    )

    {:noreply, state}
  end

  # The ports an earlier pool had handed out when it crashed: their calls go
  # on, and close them as they end (`checkin/1`). Nothing links a port to its
  # holder, so one whose holder dies first is closed from here.
  defp watch_held do
    name = {:name, String.to_charlist(Binary.path())}
    for port <- Port.list(), Port.info(port, :name) == name, do: spawn(fn -> watch(port) end)
  end

  defp watch(port) do
    monitor = Port.monitor(port)

    with {:connected, holder} <- Port.info(port, :connected) do
      watcher = Process.monitor(holder)

      receive do
        {:DOWN, ^monitor, :port, _port, _reason} ->
          :ok

        {:DOWN, ^watcher, :process, _pid, _reason} ->
          # A nested call may have taken it meanwhile, or given it back.
          Port.demonitor(monitor, [:flush])

          if Port.info(port, :connected) == {:connected, holder},
            do: catch_close(port),
            else: watch(port)
      end
    end
  end

  ## Waiting and granting

  defp enqueue(state, ref, pid, tenant, rank) do
    watcher = Process.monitor(pid)
    key = {rank, state.seq}
    queue = Map.get(state.waiting, tenant, :gb_trees.empty())

    %{
      state
      | waiting: Map.put(state.waiting, tenant, :gb_trees.insert(key, ref, queue)),
        pending:
          Map.put(state.pending, ref, %{pid: pid, tenant: tenant, key: key, watcher: watcher}),
        watchers: Map.put(state.watchers, watcher, {:waiting, ref}),
        seq: state.seq + 1
    }
  end

  defp serve_waiting(%{idle: []} = state), do: state
  defp serve_waiting(%{waiting: waiting} = state) when map_size(waiting) == 0, do: state

  defp serve_waiting(%{idle: [port | idle]} = state) do
    case next_waiter(state) do
      nil ->
        state

      ref ->
        {%{pid: pid, tenant: tenant, watcher: watcher}, state} = dequeue(state, ref)
        # The pool keeps no link, or its own end would end every call; while
        # the port is idle it owns and links it, by the `Port.connect/2` of
        # `checkin/1`.
        Process.unlink(port)
        entry = %{state.ports[port] | held: {tenant, watcher}}
        send(pid, {ref, {:ok, %{port: port, os_pid: entry.os_pid, pool: self()}}})

        serve_waiting(%{
          state
          | idle: idle,
            ports: Map.put(state.ports, port, entry),
            holding: Map.update(state.holding, tenant, 1, &(&1 + 1)),
            watchers: Map.put(state.watchers, watcher, {:holding, port})
        })
    end
  end

  # The waiter a free process goes to: of the tenants under their limit,
  # the one holding the fewest, and its call that waited longest.
  defp next_waiter(state) do
    limit = port_tenant_max()

    state.waiting
    |> Enum.reduce(nil, fn {tenant, queue}, best ->
      {key, ref} = :gb_trees.smallest(queue)
      held = Map.get(state.holding, tenant, 0)
      if held < limit, do: min(best || {{held, key}, ref}, {{held, key}, ref}), else: best
    end)
    |> case do
      nil -> nil
      {_order, ref} -> ref
    end
  end

  # The waiting calls a new process could serve: per tenant, no more than
  # its limit leaves room for.
  defp servable_waiting(%{waiting: waiting}) when map_size(waiting) == 0, do: 0

  defp servable_waiting(state) do
    limit = port_tenant_max()

    Enum.reduce(state.waiting, 0, fn {tenant, queue}, acc ->
      acc + min(:gb_trees.size(queue), max(limit - Map.get(state.holding, tenant, 0), 0))
    end)
  end

  # Takes a waiting call out of its tenant's queue, its monitor kept.
  defp dequeue(state, ref) do
    {call, pending} = Map.pop!(state.pending, ref)
    queue = :gb_trees.delete(call.key, Map.fetch!(state.waiting, call.tenant))

    waiting =
      if :gb_trees.is_empty(queue),
        do: Map.delete(state.waiting, call.tenant),
        else: Map.put(state.waiting, call.tenant, queue)

    {call, %{state | pending: pending, waiting: waiting}}
  end

  defp forget_waiter(state, ref) when is_map_key(state.pending, ref) do
    {%{watcher: watcher}, state} = dequeue(state, ref)
    Process.demonitor(watcher, [:flush])
    %{state | watchers: Map.delete(state.watchers, watcher)}
  end

  defp forget_waiter(state, _ref), do: state

  # Ends the hold on a port, if there is one.
  defp release(state, port) do
    case state.ports do
      %{^port => %{held: {tenant, watcher}} = entry} ->
        Process.demonitor(watcher, [:flush])

        holding =
          case Map.fetch!(state.holding, tenant) do
            1 -> Map.delete(state.holding, tenant)
            count -> Map.put(state.holding, tenant, count - 1)
          end

        %{
          state
          | ports: Map.put(state.ports, port, %{entry | held: nil}),
            holding: holding,
            watchers: Map.delete(state.watchers, watcher)
        }

      _not_held ->
        state
    end
  end

  # A port a caller found closed: held no more and never idle again. It
  # counts as a process until its monitor's `:DOWN`.
  defp drop_closed(state, nil), do: state

  defp drop_closed(state, port) do
    state = release(state, port)
    %{state | idle: List.delete(state.idle, port)}
  end

  ## Size

  # Starts what the waiting calls and the warm minimum need, within
  # port_max and not while backing off.
  defp grow(state, why \\ :need)
  defp grow(%{retry: retry} = state, :need) when retry != nil, do: state

  defp grow(state, why) do
    total = map_size(state.ports) + state.starting
    min = if state.warm?, do: port_min(), else: 0
    want_for_waiting = servable_waiting(state) - length(state.idle) - state.starting
    # An unavailable runtime has no waiting calls to grow for: its retry
    # tries one start anyway, or it would never come back.
    probe = if why == :retry and state.unavailable != nil, do: 1 - total, else: 0
    want = Enum.max([min - total, want_for_waiting, probe]) |> min(port_max() - total) |> max(0)

    # After a failure, one start at a time until one succeeds.
    want = if state.failures > 0, do: min(want, 1 - state.starting) |> max(0), else: want

    Enum.reduce(1..want//1, state, fn _n, acc -> start_port(acc) end)
  end

  defp start_port(state) do
    pool = self()
    preloads = Map.values(state.preload)
    starter = spawn_link(fn -> starter(pool, preloads) end)
    %{state | starting: state.starting + 1, starters: MapSet.put(state.starters, starter)}
  end

  @doc """
  Starts one host process in a process of its own, checks its hello (the
  binary is there, runs, and speaks this node's protocol) and closes it:
  `:ok`, or why not, in words that name the path. `Runtime.resolve/0`
  asks before it chooses the port runtime, so a binary of an older
  protocol is not found out only by every step failing.
  """
  @spec probe() :: :ok | {:error, String.t()}
  def probe do
    # In a process of its own that traps exits: the port is linked to the
    # process that opens it, and a host that closes its stdin before the
    # hello is written ends the port with `:epipe`, an exit signal that
    # would kill the caller (`Runtime.resolve/0` at boot) instead of
    # answering why. Trapped, it is a message `open/1` reads, so the host
    # is still killed.
    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        exit({:probe, probe_here()})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:probe, result}} ->
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        Logger.error("The WebAssembly host program probe crashed: #{inspect(reason)}")

        {:error,
         "the WebAssembly host program #{Binary.path()} cannot serve: " <>
           "the probe ended with #{inspect(reason)}"}
    after
      @probe_timeout_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)

        {:error,
         "the WebAssembly host program #{Binary.path()} cannot serve: " <>
           "the probe did not end in #{@probe_timeout_ms} ms"}
    end
  end

  defp probe_here do
    case open([]) do
      {:ok, port, os_pid} ->
        catch_close(port)
        Compiler.kill(os_pid)
        :ok

      {:error, reason} ->
        {:error, "the WebAssembly host program #{Binary.path()} cannot serve: #{reason}"}
    end
  end

  # Traps exits for the reason `probe/0` does: an `:epipe` from the port
  # is then a message `open/1` reads, and the host it started is killed.
  defp starter(pool, preloads) do
    Process.flag(:trap_exit, true)
    started = now()

    case open(preloads) do
      {:ok, port, os_pid} ->
        hand_over(pool, port, os_pid, now() - started)

      {:error, reason} ->
        send(pool, {:start_failed, reason})
    end
  end

  # A pool that went while the host started cannot take the port.
  defp hand_over(pool, port, os_pid, elapsed_ms) do
    Port.connect(port, pool)
    Process.unlink(port)
    send(pool, {:started, port, os_pid, elapsed_ms})
  rescue
    ArgumentError ->
      Compiler.kill(os_pid)
      catch_close(port)
  end

  defp open(preloads) do
    with :ok <- Binary.available(),
         {:ok, port, os_pid} <- spawn_host() do
      with :ok <- hello(port),
           :ok <- load_all(port, preloads) do
        {:ok, port, os_pid}
      else
        {:error, reason} ->
          Compiler.kill(os_pid)
          catch_close(port)
          {:error, reason}
      end
    end
  end

  # The binary may go between the check and the start (a rebuild), and
  # the process may exit before it is asked for its pid.
  defp spawn_host do
    port =
      Port.open({:spawn_executable, Binary.path()}, [
        :binary,
        {:packet, 4},
        :exit_status,
        :use_stdio,
        env: Binary.env(),
        args: ["serve" | Binary.args()]
      ])

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> {:ok, port, os_pid}
      nil -> {:error, "the host exited as it started"}
    end
  rescue
    error in [ArgumentError, ErlangError] ->
      {:error, "the host could not be started: #{Exception.message(error)}"}
  end

  defp hello(port) do
    case send_hello(port) do
      :ok -> await_hello(port)
      {:error, _reason} = error -> error
    end
  end

  # A program that exits at once (not a host at all) can close the port
  # before the hello is written, and writing to a closed port raises.
  defp send_hello(port) do
    Port.command(port, Protocol.hello())
    :ok
  rescue
    ArgumentError ->
      receive do
        {^port, {:exit_status, status}} ->
          {:error, "the host exited with status #{status} before its hello"}

        {:EXIT, ^port, reason} ->
          {:error, "the host closed its input before its hello (#{inspect(reason)})"}
      after
        0 -> {:error, "the host exited before its hello"}
      end
  end

  defp await_hello(port) do
    receive do
      {^port, {:data, frame}} ->
        case Protocol.decode_hello(frame) do
          {:ok, %{protocol: version}} when version == @protocol ->
            :ok

          {:ok, hello} ->
            {:error,
             "the host speaks protocol #{hello.protocol}, this node #{Protocol.version()}"}

          :error ->
            {:error, "the host answered hello with #{inspect(frame, limit: 8)}"}
        end

      {^port, {:exit_status, status}} ->
        {:error, "the host exited with status #{status} before its hello"}

      {:EXIT, ^port, reason} ->
        {:error, "the host closed its input before its hello (#{inspect(reason)})"}
    after
      @hello_timeout_ms -> {:error, "the host did not answer hello in #{@hello_timeout_ms} ms"}
    end
  end

  # A shipped module whose compiled file is gone (a cleaner of the
  # temporary directory) is left out rather than failing the start: every
  # start would fail, and five in a row take the runtime down for every
  # module. Its next use compiles it again (`Modules.usable?/1`) and
  # preloads the new file.
  defp load_all(port, preloads) do
    Enum.reduce_while(preloads, :ok, fn module, :ok ->
      if File.regular?(module.path) do
        case Protocol.load_into(port, module.raw, true, module.path) do
          :ok -> {:cont, :ok}
          {_error, reason} -> {:halt, {:error, "could not load a shipped module: #{reason}"}}
        end
      else
        Logger.warning(
          "The compiled file of module #{module.digest} is gone; a host process starts " <>
            "without it, and its next use compiles it again"
        )

        note_gone(module.path)

        {:cont, :ok}
      end
    end)
  end

  # Closes a process on purpose: its exit is not logged as a failure.
  defp retire(state, port) do
    catch_close(port)

    %{
      state
      | idle: List.delete(state.idle, port),
        retiring: MapSet.put(state.retiring, port)
    }
  end

  defp catch_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp reap(state) do
    idle_ms = setting(:port_idle_ms, 60_000)
    keep = if state.warm?, do: port_min(), else: 0

    {_kept, state} =
      state.idle
      |> Enum.sort_by(&state.ports[&1].idle_since, :desc)
      |> Enum.reduce({map_size(state.ports), state}, fn port, {count, acc} ->
        if count > keep and now() - acc.ports[port].idle_since > idle_ms,
          do: {count - 1, retire(acc, port)},
          else: {count, acc}
      end)

    state
  end

  defp recycle(state, rss) do
    limit = setting(:port_max_rss_mib, 512) * 1_048_576

    Enum.reduce(state.idle, state, fn port, acc ->
      if Map.get(rss, port, 0) > limit do
        Logger.info("Replacing a WebAssembly host process with #{rss[port]} bytes resident")
        retire(acc, port)
      else
        acc
      end
    end)
  end

  # Resident bytes per port: from `/proc` on Linux (a slim container may
  # have no `ps`), else from one `ps` for all of them.
  defp rss(%{ports: ports}) when map_size(ports) == 0, do: %{}

  defp rss(state) do
    if File.dir?("/proc/self"), do: proc_rss(state), else: ps_rss(state)
  end

  # A process that exited since the pool last heard of it has no status
  # file: expected, so it is left out without a log, and its `:DOWN`
  # follows.
  defp proc_rss(state) do
    for {port, entry} <- state.ports,
        {:ok, status} <- [File.read("/proc/#{entry.os_pid}/status")],
        [_line, kib] <- [Regex.run(~r/^VmRSS:\s+(\d+) kB/m, status)],
        into: %{},
        do: {port, String.to_integer(kib) * 1024}
  end

  defp ps_rss(state) do
    by_pid = Map.new(state.ports, fn {port, entry} -> {Integer.to_string(entry.os_pid), port} end)
    pids = by_pid |> Map.keys() |> Enum.join(",")

    case System.cmd("ps", ["-o", "pid=,rss=", "-p", pids], stderr_to_stdout: true) do
      {out, _status} ->
        for line <- String.split(out, "\n", trim: true),
            [pid, kib] <- [String.split(line)],
            port = by_pid[pid],
            port != nil,
            {kib, ""} <- [Integer.parse(kib)],
            into: %{},
            do: {port, kib * 1024}
    end
  rescue
    error in ErlangError ->
      Logger.warning(
        "Could not read the WebAssembly host processes' memory: #{Exception.message(error)}"
      )

      %{}
  end

  ## Settings

  defp port_min, do: setting(:port_min, Slots.limit())
  # Never below port_min: the warm processes fit within the limit.
  defp port_max, do: max(setting(:port_max, 4 * port_min()), max(port_min(), 1))

  defp port_tenant_max,
    do: max(setting(:port_tenant_max, port_max() - div(port_max(), 4)), 1)

  defp setting(key, default) do
    case Application.get_env(:alternera_plugin_wasm_framework, key) do
      value when is_integer(value) and value >= 0 -> value
      _unset -> default
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
