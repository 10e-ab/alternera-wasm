defmodule Alternera.Plugins.Javascript.Application do
  @moduledoc """
  Compiles the JavaScript module once when the package starts
  (`PluginWasmFramework.Modules.load/2`): compiling the interpreter takes a
  few hundred milliseconds, which would otherwise fall on the first step
  that runs. A module that fails to compile is logged there and fails each
  step that runs it; the application starts regardless, so the rest of the
  proxy does.

  A failed load is not kept: the first step that runs tries again
  (`Modules.load/2` compiles once, on whichever call succeeds first).
  """

  use Application

  alias Alternera.Plugins.Javascript
  alias Alternera.PluginWasmFramework.Modules

  @impl true
  def start(_type, _args) do
    Modules.load(Javascript.module_path())
    Supervisor.start_link([], strategy: :one_for_one, name: __MODULE__)
  end
end
