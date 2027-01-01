defmodule Alternera.PluginWasmFramework.Apart do
  @moduledoc """
  Work on a large value of a language step, done in a task that ends with the
  step's time. The step may run in a client's connection, where nothing else
  could stop it, and the garbage of the work would be that process's.
  """

  require Logger

  @from_bytes 1_048_576

  @doc "The size in bytes from which a value is worked on apart (1 MiB)."
  @spec from_bytes() :: pos_integer()
  def from_bytes, do: @from_bytes

  @doc """
  Runs `fun` in a task until `deadline` (monotonic ms; nil for no limit).
  `:timeout` when it was not done by then, `:crashed` (logged, as `what`)
  when it raised.
  """
  @spec run(String.t(), integer() | nil, (-> result)) :: {:ok, result} | :timeout | :crashed
        when result: term()
  def run(what, deadline, fun) do
    task = Task.Supervisor.async_nolink(Alternera.PluginWasmFramework.ReplyTasks, fun)

    case Task.yield(task, left(deadline)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        {:ok, result}

      {:exit, reason} ->
        Logger.error("#{what} could not be handled: #{inspect(reason, limit: 5)}")
        :crashed

      nil ->
        :timeout
    end
  end

  defp left(nil), do: :infinity
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
