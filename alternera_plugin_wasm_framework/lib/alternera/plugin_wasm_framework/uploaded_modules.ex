defmodule Alternera.PluginWasmFramework.UploadedModules do
  @moduledoc """
  The node's compiled uploaded modules: modules a user uploaded into a
  step, as opposed to the shipped languages' (`Modules`, kept for good in
  `:persistent_term`). Uploads come and go, so they live in an ETS table
  bounded by the size of their files (`:uploaded_cache_bytes` in the
  framework's application env, 256 MiB by default), the least recently
  used going first when a new one does not fit. A module evicted is
  compiled again from storage on its next use.

  Compiling is CPU-heavy and takes up to the runtime's compile limit
  (`Runtime.Port.Compiler.compile_timeout_ms/0`), so this server never
  compiles itself: it runs each compile as a task of its own
  (`CompileTasks`), at most `compile_concurrency/0` at once on the node,
  uploads and cache misses alike. One digest compiles once: a caller
  that asks for a digest being compiled waits for that compile. A compile
  that waits for its turn goes to the tenant running the fewest, then to
  the one asked first, so one tenant's slow uploads do not queue every
  other tenant's modules. A caller that finds no entry reads the file
  itself (in its own process, which may hold a database connection) and
  asks the server to compile it, waiting at most `compile_wait_ms/0`;
  past that the call fails with `:not_ready` while the compile finishes
  and the entry is kept for the next call. A compile that crashes is an
  error for its callers; the server goes on.

  The tables (the entries, the ownership notes and `Upload`'s rate) are
  owned by `UploadedModules.Tables`, a process that does nothing else, so
  they outlive a crash of this server.

  An entry whose runtime no longer holds what it prepared (`Runtime.Port`'s
  compiled file, removed from under the node) is a miss, and compiled
  again.

  An entry is keyed by digest only. Who may run it is not this module's
  business: a step checks that its tenant stored the file first
  (`Language`), on every run.

  Each entry keeps the module's declared parameters (`Uses`), read from
  the bytes it was compiled from, so what a step enforces is bound to
  the digest that runs.
  """

  use GenServer

  require Logger

  alias Alternera.PluginWasmFramework.ModuleFile
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Uses

  @table __MODULE__
  @owned __MODULE__.Owned
  @default_cache_bytes 256 * 1_048_576
  @compile_wait_ms 30_000
  @tasks Alternera.PluginWasmFramework.CompileTasks

  defmodule Tables do
    @moduledoc false
    # Owns the tables of `UploadedModules` and `Upload`, and does nothing
    # else: they outlive a crash of the server that works on them.
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

    @impl GenServer
    def init(_opts) do
      :ets.new(Alternera.PluginWasmFramework.UploadedModules, [
        :named_table,
        :public,
        :set,
        read_concurrency: true
      ])

      :ets.new(Alternera.PluginWasmFramework.UploadedModules.Owned, [
        :named_table,
        :public,
        :set,
        read_concurrency: true
      ])

      :ets.new(Alternera.PluginWasmFramework.Upload.Rate, [
        :named_table,
        :public,
        :set,
        write_concurrency: true
      ])

      {:ok, nil}
    end
  end

  @typedoc """
  A compiled upload: the module as `Modules` answers it, its declared
  parameters and the size of its file.
  """
  @type entry :: %{module: Modules.t(), uses: Uses.t(), size: non_neg_integer()}

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How long a step waits for its module to compile before it fails."
  @spec compile_wait_ms() :: pos_integer()
  def compile_wait_ms, do: @compile_wait_ms

  @doc """
  How many uploaded modules compile at once on the node
  (`:compile_concurrency` in the framework's env; by default a quarter of
  the schedulers, at least two).
  """
  @spec compile_concurrency() :: pos_integer()
  def compile_concurrency do
    case Application.get_env(:alternera_plugin_wasm_framework, :compile_concurrency) do
      n when is_integer(n) and n > 0 -> n
      _unset -> max(2, div(System.schedulers_online(), 4))
    end
  end

  @doc "The cache's size budget, in bytes of module files."
  @spec cache_bytes() :: pos_integer()
  def cache_bytes do
    case Application.get_env(:alternera_plugin_wasm_framework, :uploaded_cache_bytes) do
      bytes when is_integer(bytes) and bytes > 0 -> bytes
      _unset -> @default_cache_bytes
    end
  end

  @doc """
  The entry for `digest` when it is compiled on this node for `runtime`,
  marked used. An entry another runtime compiled (the runtime was
  switched, as a load profile does) is a miss: the compile that follows
  replaces it. So is one whose runtime no longer holds what it prepared
  (`Modules.usable?/1`): it is dropped.
  """
  @spec lookup(String.t(), module()) :: {:ok, entry()} | :miss
  def lookup(digest, runtime \\ Runtime.impl()) do
    case :ets.lookup(@table, digest) do
      [{^digest, %{module: %{runtime: ^runtime}} = entry, _used}] ->
        if Modules.usable?(entry.module) do
          :ets.update_element(@table, digest, {3, System.monotonic_time()})
          {:ok, entry}
        else
          Logger.warning(
            "The compiled form of uploaded WebAssembly module #{String.slice(digest, 0, 12)} " <>
              "is gone; compiling it again"
          )

          :ets.match_delete(@table, {digest, entry, :_})
          :miss
        end

      _other ->
        :miss
    end
  end

  @doc """
  The entry for `digest`, compiled from what `read` answers when it is
  not on this node. `read` runs in the calling process, only on a miss.
  `info` goes to the compile's log line and telemetry (`tenant_id`),
  and its `wait_ms` bounds the wait (`compile/3`).
  """
  @spec fetch(String.t(), (-> {:ok, binary()} | {:error, String.t()}), map(), module()) ::
          {:ok, entry()} | {:error, String.t()} | :not_ready
  def fetch(digest, read, info \\ %{}, runtime \\ Runtime.impl()) do
    case lookup(digest, runtime) do
      {:ok, entry} ->
        {:ok, entry}

      :miss ->
        with {:ok, wasm} <- read.() do
          if Modules.digest(wasm) == digest,
            do: compile(wasm, Map.put(info, :reason, :miss), runtime),
            else: {:error, "the stored file does not match its digest"}
        end
    end
  end

  @doc """
  Compiles `wasm` on this node, in a task of its own (at most
  `compile_concurrency/0` at once), and keeps it: the entry, or why it
  does not compile. Waits at most `info.wait_ms`,
  capped at `compile_wait_ms/0` (`:not_ready` then); a step passes its
  time left, so a wait never outlasts the step.
  """
  @spec compile(binary(), map(), module()) :: {:ok, entry()} | {:error, String.t()} | :not_ready
  def compile(wasm, info \\ %{}, runtime \\ Runtime.impl()) do
    {wait, info} = Map.pop(info, :wait_ms, @compile_wait_ms)
    wait = wait |> min(@compile_wait_ms) |> max(1)
    GenServer.call(__MODULE__, {:compile, wasm, info, runtime}, wait)
  catch
    :exit, {:timeout, _call} -> :not_ready
  end

  @doc """
  Whether this node has seen that `tenant_id` stored `digest`
  (`own/2`): a step checks it on every run, since the compiled module
  is shared by digest. A node forgets nothing it learned, also when
  `Alternera.PluginFileCleanup` removes the stored file.
  """
  @spec owned?(String.t() | nil, String.t()) :: boolean()
  def owned?(tenant_id, digest),
    do: :ets.member(@owned, {tenant_id, digest})

  @doc "Notes that `tenant_id` stored `digest`."
  @spec own(String.t(), String.t()) :: :ok
  def own(tenant_id, digest) do
    :ets.insert(@owned, {{tenant_id, digest}})
    :ok
  end

  @doc "Drops every entry (a test's clean slate)."
  @spec clear() :: :ok
  def clear, do: GenServer.call(__MODULE__, :clear)

  # The jobs, by `{digest, runtime}`: the bytes, who waits for them, and
  # the task compiling them (nil while queued); `tasks` finds a job by
  # its task's reference.
  @impl GenServer
  def init(_opts), do: {:ok, %{jobs: %{}, tasks: %{}, seq: 0}}

  @impl GenServer
  def handle_call({:compile, wasm, info, runtime}, from, state) do
    digest = Modules.digest(wasm)
    key = {digest, runtime}

    case {lookup(digest, runtime), Map.fetch(state.jobs, key)} do
      {{:ok, entry}, _job} ->
        {:reply, {:ok, entry}, state}

      {:miss, {:ok, job}} ->
        {:noreply, put_in(state.jobs[key], %{job | waiters: [from | job.waiters]})}

      {:miss, :error} ->
        job = %{
          wasm: wasm,
          info: info,
          tenant: info[:tenant_id],
          seq: state.seq,
          waiters: [from],
          task: nil
        }

        state = %{state | jobs: Map.put(state.jobs, key, job), seq: state.seq + 1}
        {:noreply, start_jobs(state)}
    end
  end

  def handle_call(:clear, _from, state) do
    # Jobs in flight finish and are kept; only what is compiled goes.
    :ets.foldl(fn {_d, e, _u}, :ok -> discard(e.module) end, :ok, @table)
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@owned)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])

    # Kept here, not in the task: evictions are this server's alone.
    reply =
      case result do
        {:ok, entry} ->
          keep(entry.module.digest, entry)
          {:ok, entry}

        {:error, _message} = error ->
          error
      end

    {:noreply, finish(state, ref, reply)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.tasks, ref) do
    {digest, _runtime} = state.tasks[ref]

    Logger.error(
      "The compile of uploaded WebAssembly module #{String.slice(digest, 0, 12)} " <>
        "crashed: #{inspect(reason, limit: 8)}"
    )

    {:noreply, finish(state, ref, {:error, "the module could not be compiled"})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp finish(state, ref, reply) do
    {key, tasks} = Map.pop!(state.tasks, ref)
    {job, jobs} = Map.pop!(state.jobs, key)
    Enum.each(job.waiters, &GenServer.reply(&1, reply))
    start_jobs(%{state | jobs: jobs, tasks: tasks})
  end

  # Starts queued jobs while fewer than the limit run: the tenant running
  # the fewest first, then the job asked for first.
  defp start_jobs(state) do
    if map_size(state.tasks) >= compile_concurrency() do
      state
    else
      running =
        state.jobs
        |> Map.values()
        |> Enum.reject(&is_nil(&1.task))
        |> Enum.frequencies_by(& &1.tenant)

      queued = for {key, %{task: nil} = job} <- state.jobs, do: {key, job}

      case Enum.min_by(
             queued,
             fn {_key, job} -> {Map.get(running, job.tenant, 0), job.seq} end,
             fn -> nil end
           ) do
        nil ->
          state

        {{digest, runtime} = key, job} ->
          %Task{ref: ref} =
            Task.Supervisor.async_nolink(@tasks, fn ->
              compile_now(job.wasm, digest, job.info, runtime)
            end)

          state = put_in(state.jobs[key], %{job | task: ref, wasm: nil})
          start_jobs(%{state | tasks: Map.put(state.tasks, ref, key)})
      end
    end
  end

  defp compile_now(wasm, digest, info, runtime) do
    started = System.monotonic_time(:millisecond)

    with {:ok, file} <- ModuleFile.read(wasm),
         {:ok, uses} <- Uses.parse(ModuleFile.custom(file, Uses.section())),
         {:ok, prepared} <- runtime.prepare(wasm) do
      ms = System.monotonic_time(:millisecond) - started

      entry = %{
        module: %{digest: digest, runtime: runtime, prepared: prepared},
        uses: uses,
        size: byte_size(wasm)
      }

      # Kept by the server (`handle_info/2`). Another runtime's entry for
      # the digest is replaced and not discarded: a call may still be
      # running on it, and a port runtime's file goes with the boot's
      # cache directory.
      Logger.info(
        "Compiled uploaded WebAssembly module #{String.slice(digest, 0, 12)} " <>
          "(#{byte_size(wasm)} bytes) for tenant #{inspect(info[:tenant_id])} " <>
          "in #{ms} ms (#{info[:reason] || :upload})"
      )

      :telemetry.execute(
        [:alternera, :wasm_module, :compile],
        %{duration_ms: ms, bytes: byte_size(wasm)},
        %{tenant_id: info[:tenant_id], reason: info[:reason] || :upload}
      )

      {:ok, entry}
    else
      {:error, message} ->
        Logger.warning(
          "Uploaded WebAssembly module #{String.slice(digest, 0, 12)} " <>
            "for tenant #{inspect(info[:tenant_id])} did not compile: #{message}"
        )

        {:error, message}
    end
  end

  # What a runtime holds for an evicted module goes with it (a compiled
  # file, for `Runtime.Port`).
  defp discard(%{runtime: runtime, prepared: prepared}) do
    if function_exported?(runtime, :discard, 1), do: runtime.discard(prepared)
    :ok
  end

  # Keeps the entry and drops the least recently used until the files
  # fit the budget; a file larger than the whole budget is kept alone.
  defp keep(digest, entry) do
    :ets.insert(@table, {digest, entry, System.monotonic_time()})
    budget = cache_bytes()

    total = :ets.foldl(fn {_d, e, _u}, sum -> sum + e.size end, 0, @table)

    if total > budget do
      _left =
        @table
        |> :ets.tab2list()
        |> Enum.reject(fn {d, _e, _u} -> d == digest end)
        |> Enum.sort_by(fn {_d, _e, used} -> used end)
        |> Enum.reduce_while(total, fn {d, e, _u}, left ->
          if left <= budget do
            {:halt, left}
          else
            :ets.delete(@table, d)
            discard(e.module)
            {:cont, left - e.size}
          end
        end)
    end

    :ok
  end
end
