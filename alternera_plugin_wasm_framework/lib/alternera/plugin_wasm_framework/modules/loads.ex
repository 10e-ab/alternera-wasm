defmodule Alternera.PluginWasmFramework.Modules.Loads do
  @moduledoc """
  The compiles of language modules that steps wait for
  (`Modules.load_within/3`), one at a time per module: every step that
  misses waits for the same compile, and one that gives up leaves nothing
  behind but its place in line. A compile that failed is not tried again for
  five seconds; the steps that come meanwhile get its error at once, so a
  module that cannot be compiled costs a busy node one try every few seconds
  and not one per request.
  """

  use GenServer

  alias Alternera.PluginWasmFramework.CompileTasks
  alias Alternera.PluginWasmFramework.Modules

  require Logger

  @retry_after_ms 5_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "`Modules.load/2` in a task, waited for at most `wait_ms`; `:not_ready` after that."
  @spec load(Path.t(), module(), non_neg_integer()) ::
          {:ok, Modules.t()} | {:error, String.t()} | :not_ready
  def load(path, runtime, wait_ms) do
    # An answer after the timeout never reaches this process's mailbox.
    GenServer.call(__MODULE__, {:load, path, runtime}, wait_ms)
  catch
    :exit, {:timeout, _call} ->
      Logger.warning("Language module #{path} was not compiled within #{wait_ms} ms")
      :not_ready
  end

  @impl GenServer
  def init(_opts), do: {:ok, %{jobs: %{}, tasks: %{}, failed: %{}}}

  @impl GenServer
  def handle_call({:load, path, runtime}, from, state) do
    key = {runtime, path}

    cond do
      is_map_key(state.jobs, key) ->
        {:noreply, update_in(state.jobs[key], &[from | &1])}

      error = recent_failure(state, key) ->
        {:reply, error, state}

      true ->
        task = Task.Supervisor.async_nolink(CompileTasks, fn -> Modules.load(path, runtime) end)

        {:noreply,
         %{
           state
           | jobs: Map.put(state.jobs, key, [from]),
             tasks: Map.put(state.tasks, task.ref, key),
             failed: Map.delete(state.failed, key)
         }}
    end
  end

  @impl GenServer
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.tasks, ref) do
    {_runtime, path} = state.tasks[ref]
    Logger.error("The compile of language module #{path} crashed: #{inspect(reason)}")
    {:noreply, finish(state, ref, {:error, "the language module could not be compiled"})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp finish(state, ref, result) do
    {key, tasks} = Map.pop!(state.tasks, ref)
    {waiting, jobs} = Map.pop!(state.jobs, key)
    Enum.each(waiting, &GenServer.reply(&1, result))

    failed =
      if match?({:error, _message}, result),
        do: Map.put(state.failed, key, {now() + @retry_after_ms, result}),
        else: state.failed

    %{state | tasks: tasks, jobs: jobs, failed: failed}
  end

  defp recent_failure(state, key) do
    case state.failed do
      %{^key => {until, error}} -> if now() < until, do: error
      _none -> nil
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
