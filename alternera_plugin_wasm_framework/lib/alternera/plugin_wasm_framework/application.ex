defmodule Alternera.PluginWasmFramework.Application do
  @moduledoc """
  Starts `Slots`, the node's limit on guests running at once,
  `UploadedModules`, the node's cache of uploaded modules (with the
  process that owns its tables and the tasks its compiles run in), and
  `Runtime.Port.Pool`, the processes of the port runtime. The package is a
  dependency of every language plugin, so all of them are up before a
  language step runs.

  The runtime is settled first (`Runtime.resolve/0`: the port runtime
  unless the configuration or `ALTERNERA_WASM_RUNTIME` says wasmex, or
  its host program is missing), since `Slots` sizes itself by it. The
  pool starts no process until it is used, unless `Runtime.Port` is the
  runtime: then it is warmed at once (`Pool.warm/0`), so the first
  requests find processes ready.
  """

  use Application

  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool

  @impl true
  def start(_type, _args) do
    runtime = Runtime.resolve()

    children = [
      Alternera.PluginWasmFramework.Slots,
      # The uploaded modules' tables, owned apart from the server that
      # works on them, and the tasks its compiles run in.
      Alternera.PluginWasmFramework.UploadedModules.Tables,
      {Task.Supervisor, name: Alternera.PluginWasmFramework.CompileTasks},
      # The language modules steps wait for (`Modules.load_within/3`).
      Alternera.PluginWasmFramework.Modules.Loads,
      # The large values a step works on apart (`Apart`).
      {Task.Supervisor, name: Alternera.PluginWasmFramework.ReplyTasks},
      Alternera.PluginWasmFramework.UploadedModules,
      Pool
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__) do
      if runtime == Runtime.Port, do: Pool.warm()
      {:ok, pid}
    end
  end
end
