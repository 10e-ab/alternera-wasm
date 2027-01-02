defmodule Alternera.Plugins.Lua54 do
  @moduledoc """
  The Lua 5.4 step: a Lua 5.4 script with Script's API, run on the request
  or the response in WebAssembly, where no call sees another's. What it
  returns goes where its To rows say, as Script's returned value does.

  Everything a language step does is the framework's
  (`PluginWasmFramework.Language`): settings, the env, host calls, results,
  the memory limit and the editor (`PluginWasmFramework.StepEditor`). This
  module names the language and its module, `priv/lua54.wasm`, built by
  `guest/build.sh` from `guest/lua54_guest.c` and `guest/prelude.lua`,
  which is the script's API (`docs/internals.adoc`).
  """

  use Alternera.Plugin,
    id: "lua54",
    docs: "../../../docs/lua54.md",
    guide: "../../../docs/guide.md",
    directional: true,
    stoppable: true,
    run_in_task: true,
    inline: true,
    body_handles: true,
    streams: true,
    name: "Lua 5.4",
    description:
      "Runs a Lua 5.4 script with Script's API on the body as a string and sends on the string it returns: for a change Transform's actions cannot express, on JSON or any other body. It can also set named values in its outputs table, each written where its To row says. In Stream mode its function each gets the elements of a JSON array of the body as they arrive, so a large body is never held whole."

  @behaviour Alternera.Plugin.Provisional.Analysis
  @behaviour Alternera.Plugin.Provisional.Editing

  alias Alternera.Plugins.Lua54.Editor
  alias Alternera.Plugins.Lua54.Source
  alias Alternera.PluginWasmFramework.Language

  @starter_request """
  -- req.body is the request body as a string. Return the new body;
  -- returning nothing leaves it as it was.
  return req.body
  """

  @starter_response """
  -- res.body is the response body as a string. Return the new body;
  -- returning nothing leaves it as it was.
  return res.body
  """

  # What a step starts with when it is switched to Stream: Script's own.
  stream_starter = fn base ->
    """
    stream { from = "$", omit_nulls = "none", omit_empty = false }

    -- Streams the array at from ($ is the body itself; $.items for one
    -- inside it): never held whole. each(item) gets every element as it
    -- arrives, decoded, and returns its replacement, encoded for you; nil
    -- leaves the element out. #{base}.body is not available in a stream.
    function each(item)
      return item
    end
    """
  end

  @stream_starter %{request: stream_starter.("req"), response: stream_starter.("res")}

  @doc "Where the built module is, in this installation."
  @spec module_path() :: Path.t()
  def module_path do
    # Kept from the first call on: every call of a step needs the path, and
    # `Application.app_dir/2` asks the code server, one process that all
    # calls on the node would queue at.
    case :persistent_term.get({__MODULE__, :module_path}, nil) do
      nil ->
        path = Application.app_dir(:alternera_plugin_lua54, "priv/lua54.wasm")
        :persistent_term.put({__MODULE__, :module_path}, path)
        path

      path ->
        path
    end
  end

  @doc """
  The language this plugin runs. Built per call rather than held in a
  module attribute, so the module's path is the installation's, not the
  build machine's.
  """
  @spec language() :: Language.t()
  def language do
    %Language{
      plugin: __MODULE__,
      name: "Lua 5.4",
      module_path: module_path(),
      editor_mode: "lua54",
      starter: %{request: @starter_request, response: @starter_response},
      editor: Editor,
      help: &Editor.help/1,
      stream: %{reader: &Source.read/1, starter: @stream_starter},
      format_worker: "/assets/js/lua_format_worker.js",
      # Lua 5.4 measured about eleven times a JSON body it decodes and
      # encodes again field for field (the body, its tables, the result).
      body_factor: 12
    }
  end

  @impl true
  def outputs, do: Language.outputs()

  @impl true
  def init(settings), do: Language.init(language(), settings)

  @impl true
  def load(settings), do: Language.load_step(language(), settings)

  @impl true
  def signature(settings, derived), do: Language.signature(settings, derived)

  @impl true
  def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)

  @doc "Why a step holds its body, nil for a Stream step (`Language.stream_hold/1`)."
  @spec stream_hold(map()) :: String.t() | nil
  def stream_hold(opts), do: Language.stream_hold(opts)

  @doc "Whether a step keeps the promise of `inline:` (`Language.inline?/1`)."
  @spec inline?(map()) :: boolean()
  def inline?(opts), do: Language.inline?(opts)

  @impl true
  def editor, do: Editor

  @impl true
  def describe(settings), do: Language.describe(language(), settings)

  @impl true
  def settings_schema, do: Language.settings_schema(language())

  @impl true
  def raises(settings), do: Language.raises(language(), settings)

  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Language.produces_response?(settings)

  @impl Alternera.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Language.pipelines_called(settings)

  @impl Alternera.Plugin.Provisional.Analysis
  def tenant_vars_unseen?(settings), do: Language.tenant_vars_unseen?(settings)

  @impl Alternera.Plugin.Provisional.Analysis
  def own_heap?, do: true

  @impl Alternera.Plugin.Provisional.Editing
  def initial_settings(side), do: Language.initial_settings(language(), side)

  @impl Alternera.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl Alternera.Plugin.Provisional.Editing
  def chooses_streaming?, do: true
end
