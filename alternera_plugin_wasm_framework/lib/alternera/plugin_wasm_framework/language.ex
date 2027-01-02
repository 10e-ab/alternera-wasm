defmodule Alternera.PluginWasmFramework.Language do
  @moduledoc """
  What every language step shares, the way `PluginHosts.Step` is shared by
  the plugin hosts' steps: a language plugin holds a `%Language{}` naming
  itself and its module, and delegates its callbacks here.

      def language do
        %Language{
          plugin: __MODULE__,
          name: "JavaScript",
          module_path: module_path(),
          editor_mode: "javascript",
          starter: %{request: "return req.body", response: "return res.body"},
          editor: Alternera.Plugins.Javascript.Editor,
          help: &Alternera.Plugins.Javascript.Editor.help/1,
          format_worker: "/assets/js/js_format_worker.js",
          body_factor: 12
        }
      end

      def init(settings), do: Language.init(language(), settings)
      def load(settings), do: Language.load_step(language(), settings)
      def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)
      def editor, do: Alternera.Plugins.Javascript.Editor

  `language/0` builds the struct per call rather than holding it in a
  module attribute, so `module_path` is the installation's path
  (`Application.app_dir/2`), not the build machine's. Every call of a step
  builds it: keep the path in `:persistent_term` from its first use, since
  `Application.app_dir/2` asks the node's one code server.

  The plugin declares `directional: true, stoppable: true, run_in_task:
  true, body_handles: true`. One with a Stream mode (`stream:`, a reader of
  its `stream` line, in its `%Language{}`) also declares `streams: true`
  and hands `stream_hold/1` to `stream_hold/1` here. One whose module ships with
  it also declares `inline: true` and hands `inline?/1` to `inline?/1`
  here, so its step runs in the process that runs the phase, without a
  task, unless its script names `pipeline`. It also implements
  `Plugin.Provisional.Editing`: `initial_settings(side)` from
  `initial_settings/2` here, so a step just added starts from the
  language's starter, and `configuration_toggle?/0` true, since the
  editor draws a Configuration toggle.

  Its editor is a LiveComponent of its own that hands the language and
  its callbacks to the shared `PluginWasmFramework.StepEditor`:

      defmodule Alternera.Plugins.Javascript.Editor do
        use Phoenix.LiveComponent

        alias Alternera.Plugins.Javascript
        alias Alternera.PluginWasmFramework.StepEditor

        @impl true
        def update(assigns, socket),
          do: StepEditor.update(Javascript.language(), assigns, socket)

        @impl true
        def handle_event(event, params, socket),
          do: StepEditor.handle_event(Javascript.language(), event, params, socket)

        @impl true
        def handle_async(name, result, socket),
          do: StepEditor.handle_async(Javascript.language(), name, result, socket)

        @impl true
        def render(assigns), do: StepEditor.render(Javascript.language(), assigns)

        # What the Help disclosure shows; `direction` and `prefix` given.
        def help(assigns), do: ~H"<p>The script reads req and, on the response, res.</p>"
      end

  ## Settings

  `settings_schema/1` declares them, and `init/2`, `load_step/2` and
  `errors/2` check them against it with
  `Alternera.Plugin.Settings.cast_schema/3`: keys, types, ranges, the
  direction, the To list, defaults. What it cannot say is checked here
  after it, each refusal an `Alternera.Plugin.SettingError` at its key.
  A plugin delegates `init/1` and `load/1` rather than taking `use
  Alternera.Plugin, settings: :cast`, whose `settings_opts/1` runs for a
  save and a load alike: a load must not compile the source or find the
  step's module.

  Settings are string-keyed, as a step stores them; `cast_schema/3`
  refuses a map with atom keys, so a caller holding atom keys converts
  them first.

  Close to Script's, so what a user knows carries over:

    * `direction`: `request` or `response` (`answer` in an Implementation
      of own steps, as Script);
    * `source`: the script, at most 64 KiB of UTF-8, checked on save by
      the module's `alternera_check` (a syntax error refuses the save with
      its line); blank, the step does nothing;
    * `target`, or the To list `targets` (`Plugin.Targets`): where the
      returned value goes (the direction's whole body when neither is
      given; a body target is a whole body, never a path in it), and
      `outputs` rows, each a name the script sets in `outputs`;
    * `reads_body`: whether the step holds its direction's body for the
      script. Script works this out from its Lua text; a language step
      declares it. On by default, since a body transform is the common
      case; off, the step runs on the head and holds no body (unless its
      target is its own whole body, which it then replaces without having
      read it);
    * `mode`, for a language with a Stream mode: `full_body`, or `stream`
      for a script whose `each` gets the elements of an array of the body
      as it arrives (`PluginWasmFramework.StreamScript`); absent, the
      source's. A Stream step writes the body it streams and nothing else,
      and its memory limit holds for one batch of elements
      (`PluginWasmFramework.RecordFilter`);
    * `memory_limit`: `PluginWasmFramework.MemoryLimit`.

  A step's time limit is not a setting here, as it is not in Script: the
  call runs within the step's time left (`time_left_ms`).

  ## What the script gets

  The request frame's env (`PluginWasmFramework.Frame`): `req` (headers
  with lower-case names, query, content type, the request facts a
  template reads, `path_params`), in a response step `res` (headers,
  content type, status), `vars`, `steps`, `input`, `context`, `err` in a
  catch or On error, `own` (`req` or `res`), and `mode`: `string` when the
  target takes a string (a body, a header, a query parameter), `value`
  when it takes any JSON value (a variable). Each message has
  `body_size`, nil when the step holds no body of it; the script reads a
  held body through `body_read`. A response step does not hold the
  request body.

  ## Results, as `Plugins.Script` maps them

    * a returned value goes to the target: a string for a string target
      (any other JSON value there is `invalid_result`), any JSON value
      for a variable; returning the whole body unchanged writes nothing;
    * nothing returned leaves the target as it was (`{:skip,
      :no_result}`);
    * a content type with a whole body sets the message's
      `Content-Type`; with any other target it is ignored;
    * `outputs` are the step's `outputs` output, written by its To rows;
      what it returned is its `body` output;
    * `fail(type, message, status)` is that error, on purpose;
    * a script error is `script_error` with its line (`line N: …`);
    * a trap is `script_error`, `timeout` past the time left, and a
      refused allocation (whatever the script did with it) is
      `memory_limit`, naming the setting that applied;
    * an unusable result is `invalid_result`;
    * a host call's failure the script did not handle fails the step
      with its type (`store_*`, `unresolved_variable`, a called
      pipeline's).

  After a read from a store marked secret the step marks every place it
  wrote as secret and scrubs its failures (`HostCalls`, `Plugin.Provisional.SecretReads`),
  as Script does. The guest's memory at the end of the call is the
  step's summary `memory` ("3 of 4 MiB").

  ## A module uploaded into the step

  A language with `step_module?: true` runs no shipped interpreter: the
  user uploads a compiled module into the step (`PluginWasmFramework.Upload`,
  stored through `Plugin.Provisional.Files`), and the step's settings pin
  it by digest:

    * `module`: `%{"digest" => "sha256:<hex>", "name" => "transform.wasm"}`;
      the digest alone decides which file runs, the name is the step's
      label for it;
    * `bindings`: for each kind (`stores`, `pipelines`, `variables`,
      `secrets`), the module's declared parameter names to the tenant's
      real names (`PluginWasmFramework.Uses`); a save refuses a declared
      parameter left unbound;
    * `source` is the step's configuration text, handed to the module as
      the request frame's source and checked on save by its
      `alternera_check`; empty is an empty text, not "do nothing".

  A run checks first that the step's tenant stored the file
  (`Files.info/3`, remembered per node), so a step never runs a digest
  only another tenant uploaded, though the compiled module is shared by
  digest (`UploadedModules`). On a miss the module compiles before the
  call (at most `UploadedModules.compile_concurrency/0` at once on the
  node), waiting at most the step's time left less a margin, and at most
  `UploadedModules.compile_wait_ms/0` (then `module_not_ready`); the
  wait comes out of the time the run then has. Host calls go through the
  module's declaration and the step's bindings (`Uses.translate/3`).
  `init/1` has no tenant: it checks the configuration and the bindings
  against the file found by digest alone (`Files.any_bytes/2`); that the
  tenant stored it is checked by the application when the pipeline is
  saved (`pinned_files/1`).

  ## Memory and the held-bytes budget

  Before the call the step claims what it brings into the call against
  the application's held-bytes budget (`Plugin.Host.claim_held_bytes/2`,
  one byte per byte: the request frame and the body it holds) and gives
  it back after. The guest's memory past a free floor is claimed by the
  runtime (`claim: true` in the call's limits: `Runtime.Port` as it
  grows, `Runtime.Wasmex` as its whole limit before the call), and a
  reply of 64 KiB or more while it is decoded. A refused claim fails the
  step as the application's own refusals do
  (`Plugin.Host.claim_refusal/2`).
  """

  require Logger

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Error
  alias Alternera.Plugin.Host
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Analysis
  alias Alternera.Plugin.Provisional.Calls
  alias Alternera.Plugin.Provisional.Files
  alias Alternera.Plugin.Provisional.Reads
  alias Alternera.Plugin.Provisional.Reductions
  alias Alternera.Plugin.Provisional.SecretReads
  alias Alternera.Plugin.Provisional.Store
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugin.Signature
  alias Alternera.Plugin.Targets
  alias Alternera.Plugin.Variables
  alias Alternera.PluginWasmFramework.Apart
  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.HostCalls
  alias Alternera.PluginWasmFramework.LogText
  alias Alternera.PluginWasmFramework.MemoryLimit
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.RecordFilter
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.StreamScript
  alias Alternera.PluginWasmFramework.UploadedModules
  alias Alternera.PluginWasmFramework.Uses

  @enforce_keys [:plugin, :name, :editor_mode, :starter, :editor]
  defstruct [
    :plugin,
    :name,
    :editor_mode,
    :starter,
    :editor,
    module_path: nil,
    step_module?: false,
    help: nil,
    format_worker: nil,
    stream: nil,
    body_factor: 8
  ]

  @typedoc """
  A language: its plugin module, the name a user sees ("JavaScript"),
  the path of its built `.wasm`, the starter source for each side and
  the step editor (its own LiveComponent over `StepEditor`). For that
  editor:

    * `editor_mode`: the `data-language` the proxy's code editor gets,
      a language the plugin registers in the code editor ("javascript");
      one it does not know is plain text;
    * `help`: a function component (`&Mod.help/1`) shown under the
      editor's Help disclosure, given the assigns `direction`
      (`"request"`, `"response"` or `"answer"`) and `prefix`; nil, no
      Help disclosure;
    * `format_worker`: the static path of the Web Worker the Format
      button formats the source with (`"/assets/js/js_format_worker.js"`);
      nil, no Format button;
    * `stream`: the reader of a Stream script (`t:StreamScript.reader/0`)
      and the source such a step starts with on each side, for a language
      whose module has `alternera_records`; nil, no Stream mode;
    * `step_module?`: true for a step whose module the user uploads into
      the step (`module_path` nil): see "A module uploaded into the step";
    * `body_factor`: the multiple of the body a Body × memory limit
      starts at, and takes when a setting names none: about what the
      interpreter needs for a JSON body it decodes and encodes again
      (`MemoryLimit`); 8 unless the language says otherwise.
  """
  @type t :: %__MODULE__{
          plugin: module(),
          name: String.t(),
          module_path: Path.t() | nil,
          step_module?: boolean(),
          editor_mode: String.t(),
          starter: %{request: String.t(), response: String.t()},
          editor: Alternera.Plugin.editor(),
          help: (map() -> Phoenix.LiveView.Rendered.t()) | nil,
          format_worker: String.t() | nil,
          stream:
            %{
              reader: StreamScript.reader(),
              starter: %{request: String.t(), response: String.t()}
            }
            | nil,
          body_factor: pos_integer()
        }

  @max_name_bytes 255
  @max_source_bytes 64 * 1024
  # The most of a failure's text one warning in the node's log carries.
  @max_warning_bytes 1024
  # The runtime's deadline is the step's time left less this: a call
  # ends a little after its deadline (wasmex answers nothing at a
  # timeout and `Runtime.Wasmex` waits 50 ms past it; `Runtime.Port`
  # waits for the host's time-out answer), and the step must answer
  # before the runner stops it at its time left, with room for a loaded
  # node.
  @deadline_margin_ms 200
  @claim_reply_from 65_536
  @default_time_ms 10_000
  # Where a run counts the time its host calls took, in the process.
  @host_us {__MODULE__, :host_us}
  @check_time_ms 2_000

  ## Starting

  @doc """
  Compiles the language's module once on this node (`Modules.load/2`):
  call it from the plugin package's application `start/2`, so the first
  request does not wait 150 to 500 ms for it.
  """
  @spec load(t()) :: {:ok, Modules.t()} | {:error, String.t()}
  def load(%__MODULE__{module_path: path}) when is_binary(path), do: Modules.load(path)

  ## Settings

  @doc "What a step produces: the returned value (`body`) and the named `outputs`."
  @spec outputs() :: [Alternera.Plugin.output()]
  def outputs do
    [
      %{
        name: "body",
        label: "Returned value",
        description: "What the script returns, with the content type it sets",
        kind: :body,
        keyed?: false,
        default?: true
      },
      %{
        name: "outputs",
        label: "Named value",
        description: "A value the script sets in its outputs, by name",
        kind: :value,
        keyed?: true,
        default?: false
      }
    ]
  end

  @doc "The largest source a step takes, in bytes."
  @spec max_source_bytes() :: pos_integer()
  def max_source_bytes, do: @max_source_bytes

  @doc """
  Checks a step's settings and prepares them (`c:Alternera.Plugin.init/1`):
  the schema's checks (`settings_schema/1`, through
  `Alternera.Plugin.Settings.cast_schema/3`), then what it cannot say, the
  source compiled by the module's `alternera_check`. Each error is worded
  as `Settings.message/2` words it.
  """
  @spec init(t(), term()) :: {:ok, map()} | {:error, [String.t()]}
  def init(lang, settings), do: lang |> prepare(settings, true) |> rendered(lang)

  @doc """
  Prepares saved settings for a run (`c:Alternera.Plugin.load/1`) as
  `init/2` does, without compiling the source or finding the step's
  module: they were checked when they were saved, and a load prepares
  every step of a tenant's pipelines. A source that no longer compiles
  fails its runs as a `script_error`.
  """
  @spec load_step(t(), term()) :: {:ok, map(), [String.t()]} | {:error, [String.t()]}
  def load_step(lang, settings) do
    with {:ok, opts} <- lang |> prepare(settings, false) |> rendered(lang), do: {:ok, opts, []}
  end

  @doc """
  What `load_step/2` refuses in `settings`, each at its key
  (`Alternera.Plugin.SettingError`), `[]` for nothing: the step editor's
  check as the settings are edited.
  """
  @spec errors(t(), term()) :: [SettingError.t()]
  def errors(lang, settings) do
    case prepare(lang, settings, false) do
      {:ok, _opts} -> []
      {:error, errors} -> errors
    end
  end

  @doc "`error` in the words `init/2` gives it (`Settings.message/2`)."
  @spec message(t(), SettingError.t()) :: String.t()
  def message(lang, error), do: Settings.message(settings_schema(lang), error)

  defp rendered({:ok, opts}, _lang), do: {:ok, opts}
  defp rendered({:error, errors}, lang), do: {:error, Enum.map(errors, &message(lang, &1))}

  defp prepare(%__MODULE__{} = lang, settings, check?) do
    cast =
      Settings.cast_schema(settings_schema(lang), settings,
        directional: true,
        outputs: outputs(),
        configurable: []
      )

    with {:ok, %Settings{values: values} = cast} <- cast,
         {:ok, memory} <- memory(values["memory_limit"], values["reads_body"], lang.body_factor),
         {:ok, target, rows} <- targets(cast),
         {:ok, step_module} <- step_module(lang, values, check?),
         {:ok, source} <- source(lang, values["source"], check?, step_module),
         mode = StreamScript.mode(reader(lang), values["mode"], source),
         :ok <- full_body(mode, lang, source),
         {:ok, stream} <- stream(mode, lang, source, cast, {target, rows}) do
      {:ok,
       %{
         step_module: step_module,
         direction: cast.side,
         answer?: cast.direction == :answer,
         source: source,
         target: target,
         target_row?:
           target != nil and
             (Map.has_key?(settings, "target") or Map.has_key?(settings, "targets")),
         outputs: rows,
         reads_body: values["reads_body"],
         mode: mode,
         stream: stream,
         memory: memory
       }}
    end
  end

  @doc "The language's reader of a Stream script, nil for one without a Stream mode."
  @spec reader(t()) :: StreamScript.reader() | nil
  def reader(%__MODULE__{stream: nil}), do: nil
  def reader(%__MODULE__{stream: %{reader: reader}}), do: reader

  # A Full body script that is a Stream script by mistake: it would run
  # once, define functions nobody calls and return nothing.
  defp full_body(:full_body, lang, source) when is_binary(source) do
    with {:error, message} <- StreamScript.full_body(reader(lang), source),
         do: refused(["source"], message)
  end

  defp full_body(_mode, _lang, _source), do: :ok

  # What a Stream step reads of its script before the body arrives; nil for
  # a Full body step, and for one without a source, which does nothing. A
  # stream replaces the body it reads and writes nowhere else.
  defp stream(:stream, lang, source, cast, {target, rows}) when is_binary(source) do
    cond do
      cast.values["reads_body"] == false ->
        refused(
          ["reads_body"],
          "a Stream script gets its body as it arrives: leave reads_body out, or switch to Full body"
        )

      rows != [] ->
        refused(["targets"], "a Stream script (each) cannot write outputs rows")

      target != own_location(cast.side) ->
        refused(
          ["targets"],
          "a stream replaces the body it streams: switch to Full body to write elsewhere"
        )

      true ->
        with {:error, message} <- StreamScript.read(reader(lang), source, cast.side),
             do: refused(["source"], message)
    end
  end

  defp stream(_mode, _lang, _source, _cast, _targets), do: {:ok, nil}

  defp memory(setting, reads_body?, body_factor) do
    case MemoryLimit.parse(setting, reads_body?, body_factor) do
      {:ok, limit} -> {:ok, limit}
      {:error, key, message} -> refused(["memory_limit" | key], message)
    end
  end

  # The To list, the single `target` read as its one row: the body row is
  # the target, the rest outputs rows. Without either, the direction's
  # whole body (an answer's response body); a list without a body row
  # writes the returned value nowhere.
  defp targets(%Settings{targets: rows, direction: direction, raw: raw}) do
    rows = Enum.with_index(rows || [])

    case Enum.split_with(rows, fn {row, _at} -> row.output == "body" end) do
      {[], output_rows} ->
        listed? = Map.has_key?(raw, "targets") or Map.has_key?(raw, "target")
        target = if listed?, do: nil, else: Location.own_body_at(direction)
        {:ok, target, Enum.map(output_rows, &elem(&1, 0))}

      {[{%{to: %{in: kind, path: [_ | _]}}, at}], _rows}
      when kind in [:request_body, :response_body] ->
        refused(
          ["targets", at, "to"],
          "to: a script writes a whole body; to change one field, decode and encode the body in the script"
        )

      {[{row, _at}], output_rows} ->
        {:ok, row.to, Enum.map(output_rows, &elem(&1, 0))}

      {[_first, _second | _more], _rows} ->
        refused(["targets"], "targets must send the returned value to one place: one Result row")
    end
  end

  # The uploaded module a step pins and its bindings. With `check?` the
  # module is found by digest (compiled when this node has not yet) and
  # the bindings checked against what it declares; a load checks the
  # shape only, and the run checks the rest.
  defp step_module(%__MODULE__{step_module?: false}, _values, _check?), do: {:ok, nil}

  defp step_module(lang, %{"module" => module} = values, check?) do
    "sha256:" <> digest = module["digest"]

    with {:ok, bindings} <- bindings(values["bindings"]),
         {:ok, entry} <- if(check?, do: any_entry(lang, digest), else: {:ok, nil}),
         :ok <- if(entry, do: bound(entry.uses, bindings), else: :ok) do
      {:ok, %{digest: digest, name: module["name"], bindings: bindings, entry: entry}}
    end
  end

  defp bindings(bindings) do
    case Uses.bindings(bindings) do
      {:ok, bindings} -> {:ok, bindings}
      {:error, message} -> refused(["bindings"], message)
    end
  end

  defp bound(uses, bindings) do
    case binding_errors(uses, bindings) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc """
  The bindings' problems against the module's declaration
  (`Uses.check_bindings/2`), each at its parameter's key
  (`["bindings", "stores", "sessions"]`).
  """
  @spec binding_errors(Uses.t(), Uses.bindings()) :: [SettingError.t()]
  def binding_errors(uses, bindings) do
    for {kind, name, problem} <- Uses.check_bindings(uses, bindings),
        do: SettingError.new(["bindings", Atom.to_string(kind), name], problem)
  end

  # The module by digest alone, whichever tenant stored it: a save has no
  # tenant here (see the moduledoc).
  defp any_entry(lang, digest) do
    plugin_id = lang.plugin.__plugin__().id

    case UploadedModules.fetch(digest, fn -> any_bytes(plugin_id, digest) end) do
      {:ok, entry} ->
        {:ok, entry}

      :not_ready ->
        refused(["module"], "module is still being compiled on this node; save again shortly")

      {:error, message} ->
        refused(["module"], "module sha256:#{digest}: #{message}")
    end
  end

  defp any_bytes(plugin_id, digest) do
    case Files.any_bytes(plugin_id, digest) do
      {:ok, bytes} -> {:ok, bytes}
      :not_found -> {:error, "no such module is stored"}
      {:error, message} -> {:error, "it could not be read (#{message})"}
    end
  end

  # A module's configuration is checked by the module, empty or not.
  defp source(lang, nil, check?, %{} = step_module), do: source(lang, "", check?, step_module)
  defp source(_lang, nil, _check?, nil), do: {:ok, nil}

  defp source(lang, source, check?, step_module) do
    cond do
      step_module == nil and String.trim(source) == "" -> {:ok, nil}
      not String.valid?(source) -> refused(["source"], "source must be valid UTF-8")
      not check? -> {:ok, source}
      true -> checked(lang, source, step_module)
    end
  end

  # A module's configuration is checked by the module, a source by the
  # language's.
  defp checked(lang, source, step_module) do
    result =
      if step_module,
        do: check_with(lang, step_module.entry.module, source),
        else: check(lang, source)

    case result do
      :ok -> {:ok, source}
      {:error, problems} -> {:error, source_errors(lang, problems)}
    end
  end

  @doc """
  A compile check's problems (`check/2`, `check_with/3`) as errors at
  `["source"]`: the source does not compile, or the step's module
  refuses its configuration.
  """
  @spec source_errors(t(), [String.t()]) :: [SettingError.t()]
  def source_errors(%__MODULE__{step_module?: true}, problems),
    do:
      Enum.map(problems, &SettingError.new(["source"], "source is refused by the module: " <> &1))

  def source_errors(_lang, problems),
    do: Enum.map(problems, &SettingError.new(["source"], "source does not compile: " <> &1))

  defp refused(key, message), do: {:error, [SettingError.new(key, message)]}

  @doc """
  Compiles `source` without running it (the module's `alternera_check`):
  `:ok`, or the problems as `"line N: message"`.
  """
  @spec check(t(), String.t()) :: :ok | {:error, [String.t()]}
  def check(%__MODULE__{} = lang, source) do
    case load(lang) do
      {:ok, module} -> check_with(lang, module, source)
      {:error, message} -> {:error, ["the language module is not available: #{message}"]}
    end
  end

  @doc """
  As `check/2`, with the module given: a module uploaded into a step
  (`UploadedModules`) checks its configuration this way.
  """
  @spec check_with(t(), Modules.t(), String.t()) :: :ok | {:error, [String.t()]}
  def check_with(%__MODULE__{} = lang, module, source) do
    limits = %{timeout_ms: @check_time_ms, memory_bytes: MemoryLimit.ceiling_mib() * 1_048_576}

    with {{:ok, json}, _stats, _state} <-
           Modules.call(
             module,
             fn -> check_module(lang, module.digest) end,
             "alternera_check",
             source,
             limits,
             no_host(),
             full_time: true
           ),
         :ok <- Frame.decode_check(json) do
      :ok
    else
      {:error, problems} when is_list(problems) ->
        last = source_lines(source)

        {:error,
         Enum.map(problems, fn {line, message} -> at_line(within(line, last), message) end)}

      {other, _stats, _state} ->
        {:error, ["the source could not be checked: #{failure_text(other)}"]}
    end
  end

  # The module of a check again, when its compiled form was gone.
  defp check_module(%__MODULE__{step_module?: true} = lang, digest) do
    plugin_id = lang.plugin.__plugin__().id

    case UploadedModules.fetch(digest, fn -> any_bytes(plugin_id, digest) end) do
      {:ok, entry} -> {:ok, entry.module}
      :not_ready -> {:error, "it is still being compiled"}
      {:error, message} -> {:error, message}
    end
  end

  defp check_module(lang, _digest), do: load(lang)

  defp no_host, do: Runtime.no_host()

  # A guest that wraps the source (JavaScript's `(function () {<source>\n})`)
  # puts an error at the end of input on the wrapper's closing line, one
  # past the source's last: that is the last line the editor can mark.
  defp within(line, last) when is_integer(line) and line > last, do: last
  defp within(line, _last), do: line

  defp source_lines(source), do: source |> String.split("\n") |> length()

  defp at_line(nil, message), do: message
  defp at_line(line, message), do: "line #{line}: #{message}"

  @doc "`Response: JavaScript, 12 lines`."
  @spec describe(t(), term()) :: String.t()
  def describe(%__MODULE__{name: name} = lang, settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    direction =
      case settings["direction"] do
        direction when direction in ~w(request response) -> String.capitalize(direction)
        "answer" -> "Answer"
        _other -> "No direction"
      end

    lines =
      case settings["source"] do
        source when is_binary(source) and source != "" ->
          count = source |> String.trim_trailing() |> String.split("\n") |> length()
          "#{count} line#{if count == 1, do: "", else: "s"}"

        _none ->
          "no source"
      end

    if lang.step_module?,
      do: "#{direction}: #{name}, #{module_label(settings["module"])}",
      else: "#{direction}: #{name}, #{lines}"
  end

  def describe(%__MODULE__{name: name}, _settings), do: "#{name}: none"

  defp module_label(%{"digest" => "sha256:" <> hex, "name" => file}) when is_binary(file),
    do: "#{file}, sha256:#{String.slice(hex, 0, 8)}…"

  defp module_label(_none), do: "no module"

  @doc "The settings a new step starts with on `side`: the language's starter."
  @spec initial_settings(t(), :request | :response) :: map()
  def initial_settings(%__MODULE__{starter: starter} = lang, side) do
    settings = %{"source" => Map.fetch!(starter, side), "reads_body" => true}
    if lang.stream, do: Map.put(settings, "mode", "full_body"), else: settings
  end

  @doc """
  The stored files a step's settings pin
  (`Plugin.Provisional.Files.pinned_files/1`): its module's, with the
  step's name for it.
  """
  @spec pinned_files(map()) :: [Alternera.Plugin.Provisional.Files.pinned()]
  def pinned_files(settings) do
    case settings["module"] do
      %{"digest" => "sha256:" <> hex} = module when is_binary(hex) ->
        name = module["name"]
        [%{digest: hex, name: if(is_binary(name), do: name)}]

      _none ->
        []
    end
  end

  @doc "The settings schema (`c:Alternera.Plugin.settings_schema/0`)."
  @spec settings_schema(t()) :: [Alternera.Plugin.schema_field()]
  def settings_schema(%__MODULE__{name: name} = lang) do
    [
      %{
        key: "direction",
        type: :direction,
        allows: [:request, :response, :answer],
        required: true,
        description:
          "When the script runs: on the request, or on the response, where it reads the response too (`answer` in an Implementation of own steps)."
      },
      %{
        key: "source",
        configurable: false,
        type: :string,
        required: false,
        max_length: @max_source_bytes,
        description:
          "The #{name} script, at most #{div(@max_source_bytes, 1024)} KiB; it must compile. It reads `req`, the request, and in a response step `res`, the response (headers with lower-case names, the content type, and the body through its reader when the step reads its body), `vars`, `steps`, `input` and `context`, and in a catch or On error `err`; it may set named values in `outputs`. What it returns goes to `target`: a string for a body, a header or a query parameter, any JSON value for a variable; nothing leaves the target as it was. Each call runs with the step's time left and the memory limit. Without a source the step does nothing."
      },
      %{
        key: "reads_body",
        configurable: false,
        type: :boolean,
        required: false,
        default: true,
        description:
          "Whether the step holds its direction's body for the script; on when absent. Off, the step runs on the message's head and holds no body."
      },
      MemoryLimit.schema_field(lang.body_factor),
      Location.schema_field(
        "target",
        "Where the returned value goes. Defaults to the whole body of the step's direction.",
        false
      ),
      Targets.schema_field(
        outputs(),
        "The returned value goes to one place at most (a Result row); outputs rows each take a name the script sets in its outputs."
      )
    ] ++ mode_field(lang) ++ module_fields(lang)
  end

  defp mode_field(%__MODULE__{stream: nil}), do: []

  defp mode_field(_lang) do
    [
      %{
        key: "mode",
        configurable: false,
        type: :enum,
        values: ["stream", "full_body"],
        required: false,
        description:
          "`stream`: the script's `each` is called per element of an array of the body as it arrives, so the body is never held whole; `full_body`: the script runs once. Absent, the source's: `stream` when it defines `each`. A source that does not match its mode is refused."
      }
    ]
  end

  defp module_fields(%__MODULE__{step_module?: false}), do: []

  defp module_fields(_lang) do
    [
      %{
        key: "module",
        configurable: false,
        type: :map,
        required: true,
        fields: [
          %{
            key: "digest",
            type: :string,
            required: true,
            pattern: "\\Asha256:[0-9a-f]{64}\\z",
            description: "The module's SHA-256, `sha256:` and 64 hex digits."
          },
          %{
            key: "name",
            type: :string,
            required: true,
            min_length: 1,
            max_length: @max_name_bytes,
            description: "The name of the file it was uploaded from."
          }
        ],
        description: "The compiled .wasm module uploaded into the step, by digest and file name."
      },
      %{
        key: "bindings",
        configurable: false,
        type: :map,
        required: false,
        description:
          "For each kind (`stores`, `pipelines`, `variables`, `secrets`), the module's parameter names mapped to the names they stand for."
      }
    ]
  end

  @doc """
  The errors a step may fail with (`c:Alternera.Plugin.raises/1`): the
  limits', a script error, and `:others`, since the types a script's
  `fail` names cannot be read from a source the proxy does not parse.
  """
  @spec raises(t(), map()) :: [String.t() | :others]
  def raises(%__MODULE__{step_module?: true}, _settings),
    do: [
      "script_error",
      "timeout",
      "memory_limit",
      "invalid_result",
      "body_too_large",
      "module_not_found",
      "module_not_ready",
      "not_declared",
      "not_bound",
      :others
    ]

  def raises(%__MODULE__{stream: nil}, _settings),
    do: ["script_error", "timeout", "memory_limit", "invalid_result", "body_too_large", :others]

  # `malformed_body`: a body that stops being the array a Stream script reads.
  def raises(_lang, _settings),
    do: [
      "script_error",
      "timeout",
      "memory_limit",
      "invalid_result",
      "body_too_large",
      "malformed_body",
      :others
    ]

  @doc "As Script: a step that names no place, or whose To rows write the response, makes one."
  @spec produces_response?(map()) :: boolean()
  def produces_response?(settings) do
    (not Map.has_key?(settings, "target") and not Map.has_key?(settings, "targets")) or
      Analysis.rows_write_response?(settings)
  end

  ## What the proxy reads of a step

  @doc """
  `[]`: a script may call any pipeline by a name built at run time, and
  the proxy cannot read the calls out of a source it does not parse. A
  list, even empty, says the step calls with inputs the proxy cannot see
  (`Plugin.Provisional.Analysis.pipelines_called/1`): no pipeline's input
  is reported as never passed, and no pipeline counts as uncalled because
  of it. Callees are found by name when the call runs, and a release
  holds every pipeline of the tenant, so nothing needs the names ahead.
  The cost: the flow draws no edge to a callee, and a renamed pipeline is
  not renamed in the source.
  """
  @spec pipelines_called(map()) :: [String.t()]
  def pipelines_called(_settings), do: []

  @doc """
  For a module uploaded into the step: the pipelines its bindings name,
  the only ones it can call, so the flow draws them and a cycle check
  sees them. A renamed pipeline is not renamed in the bindings: the
  binding then names a pipeline that no longer exists, and the call
  answers `not_found` until the step is bound again.
  """
  @spec bound_pipelines(map()) :: [String.t()]
  def bound_pipelines(settings), do: settings |> bound_names("pipelines") |> Enum.sort()

  @doc """
  For a module uploaded into the step: the named stores its bindings
  name, as `{reads, writes}` (`Plugin.Provisional.Analysis.stores/1`).
  The operations a module declares on a store are in the module, not in
  the settings, so every bound store counts as read and written.
  """
  @spec bound_stores(map()) :: {[String.t()], [String.t()]}
  def bound_stores(settings) do
    names = settings |> bound_names("stores") |> Enum.sort()
    {names, names}
  end

  @doc """
  For a module uploaded into the step: `settings` with every store
  binding that names `old` naming `new` (`Plugin.Provisional.Analysis.rename/4`).
  A store is the only name of the proxy's the bindings hold that
  `stores/1` reports, so any other kind is `:unknown`.
  """
  @spec rename_bound(map(), atom() | tuple(), String.t(), String.t()) :: {:ok, map()} | :unknown
  def rename_bound(settings, :store, old, new) do
    key = if Map.has_key?(settings, :bindings), do: :bindings, else: "bindings"

    case Map.get(settings, key) do
      %{} = bindings ->
        {:ok, Map.put(settings, key, rename_in_kind(bindings, "stores", old, new))}

      _none ->
        {:ok, settings}
    end
  end

  def rename_bound(_settings, _kind, _old, _new), do: :unknown

  defp rename_in_kind(bindings, kind, old, new) do
    key =
      if Map.has_key?(bindings, String.to_existing_atom(kind)),
        do: String.to_existing_atom(kind),
        else: kind

    case Map.get(bindings, key) do
      %{} = names ->
        Map.put(
          bindings,
          key,
          Map.new(names, fn {param, name} -> {param, if(name == old, do: new, else: name)} end)
        )

      _none ->
        bindings
    end
  end

  defp bound_names(settings, kind) do
    case settings["bindings"] || settings[:bindings] do
      %{} = bindings ->
        case Map.get(bindings, kind) || Map.get(bindings, String.to_existing_atom(kind)) do
          %{} = names -> names |> Map.values() |> Enum.filter(&is_binary/1) |> Enum.uniq()
          _none -> []
        end

      _none ->
        []
    end
  end

  @doc "True: a script may read a tenant variable by a name built at run time."
  @spec tenant_vars_unseen?(map()) :: boolean()
  def tenant_vars_unseen?(settings), do: source_of(settings) != nil

  defp source_of(settings) do
    case Map.get(settings, "source") || Map.get(settings, :source) do
      source when is_binary(source) -> if String.trim(source) == "", do: nil, else: source
      _none -> nil
    end
  end

  ## The signature

  @doc """
  The step's signature (`c:Alternera.Plugin.signature/2`). Nothing can
  be read from a source the proxy does not parse, so the step reads the
  whole exchange (`reads_any`: the variables and step outputs as parts),
  may read the tenant's variables by any name and hand on a secret's
  reference. Its own body is read when `reads_body` is on or its target
  is that whole body; with a whole-body target the step writes it and its
  `Content-Type`.
  """
  @spec signature(map(), Signature.t()) :: Signature.t()
  def signature(settings, derived), do: signature(nil, settings, derived)

  @doc """
  As `signature/2`, for `lang`: a module uploaded into the step reads the
  tenant variables and secrets its bindings name and no others, so they
  are its templates (a save checks them, a release lists them), and it
  reads the tenant's variables only when it binds one.
  """
  @spec signature(t() | nil, map(), Signature.t()) :: Signature.t()
  def signature(%__MODULE__{step_module?: true}, settings, derived) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    variables = bound_names(settings, "variables")
    secrets = bound_names(settings, "secrets")

    templates =
      Enum.map(variables, &template("{{#{&1}}}", "variables")) ++
        Enum.map(secrets, &template("{{secret.#{&1}}}", "secrets"))

    derived = %{
      derived
      | templates: derived.templates ++ templates,
        tenant_vars: variables != [] or secrets != [],
        secret_references: secrets != []
    }

    signature_of(settings, %{derived | reads_any: true})
  end

  def signature(_lang, settings, derived) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    derived = %{derived | reads_any: true, tenant_vars: true, secret_references: true}
    signature_of(settings, derived)
  end

  defp template(text, kind),
    do: %{text: text, at: ["bindings", kind], secrecy: :secret, label: nil}

  defp signature_of(settings, derived) do
    case place(settings) do
      {direction, access, target} ->
        own = own_location(direction)
        reads_body? = settings["reads_body"] != false
        body_reads = if reads_body? or target == own, do: [own], else: []

        default =
          if Map.has_key?(settings, "target") or Map.has_key?(settings, "targets"),
            do: [],
            else: Enum.reject([target], &is_nil/1)

        %{
          derived
          | reads:
              derived.reads ++
                entries(body_reads) ++ [Signature.part_entry(:vars), Signature.part_entry(:steps)],
            writes: derived.writes ++ entries(default) ++ entries(type_write(target, access))
        }

      :error ->
        derived
    end
  end

  # Where the returned value goes, from stored settings, without checking
  # the rest: the direction and the To list cast alone.
  defp place(settings) do
    schema = [
      %{
        key: "direction",
        type: :direction,
        allows: [:request, :response, :answer],
        required: true
      },
      Location.schema_field("target", "", false),
      Targets.schema_field(outputs())
    ]

    with {:ok, cast} <-
           Settings.cast_schema(schema, Map.take(settings, ~w(direction target targets)),
             outputs: outputs(),
             configurable: []
           ),
         {:ok, target, _rows} <- targets(cast) do
      {cast.side, cast.direction, target}
    else
      _refused -> :error
    end
  end

  defp entries(locations), do: Enum.map(locations, &%{location: &1, at: []})

  defp type_write(%{in: body, path: nil}, access)
       when body == :request_body or (body == :response_body and access != :request),
       do: [content_type_header(body)]

  defp type_write(_target, _access), do: []

  # A constant name: its lower-case form written out (`Location.header/2`),
  # so no call lower-cases it.
  defp content_type_header(:request_body),
    do: %{in: :request_headers, name: "Content-Type", lower: "content-type"}

  defp content_type_header(:response_body),
    do: %{in: :response_headers, name: "Content-Type", lower: "content-type"}

  defp own_location(:request), do: %{in: :request_body, path: nil}
  defp own_location(:response), do: %{in: :response_body, path: nil}

  defp own_phase(:request), do: :request_body
  defp own_phase(:response), do: :response_body

  ## A call

  @doc """
  Whether a step with these prepared settings keeps the promise of
  `inline: true` (`Alternera.Plugin`, "Steps that run inline"), for a
  plugin's own `inline?/1`.

  A call ends within the step's time on the port runtime: the guest is
  stopped at its deadline, a host that does not answer is given up on
  within the margin, and each wait on the way takes its time from the
  step's. It leaves no link, monitor or message behind. A script that
  names `pipeline` may run another pipeline, whose steps promised nothing,
  so it does not; nor does one that lists a store, which may read a
  thousand values of any size, as the Store step's `list` does not; nor does any on the wasmex runtime, where a missed
  deadline is noticed a second late.
  """
  @spec inline?(map()) :: boolean()
  def inline?(%{source: source}) when is_binary(source),
    do: Runtime.impl() == Runtime.Port and not names_pipeline?(source) and not lists?(source)

  def inline?(_opts), do: true

  @doc """
  Why a step with these prepared settings holds its body, or nil for a
  Stream step: a streaming plugin's own `stream_hold/1`
  (`Alternera.Plugin.CallAdapter`).
  """
  @spec stream_hold(map()) :: String.t() | nil
  def stream_hold(%{stream: %{}}), do: nil
  def stream_hold(_opts), do: "Full body mode: the script runs on the whole body"

  @doc """
  Runs the step once (`c:Alternera.Plugin.call/3`). `context` may carry
  `:runtime_limits` (`%{timeout_ms:, memory_bytes:}`) to replace the
  call's limits, for a test. A Stream step answers the filter its body goes
  through instead (`PluginWasmFramework.RecordFilter`), held or not: a held
  body is fed to it in pieces too.
  """
  @spec call(t(), Inputs.t(), map(), map()) :: term()
  def call(_lang, _inputs, %{source: nil}, _context), do: {:skip, :no_script}

  def call(%__MODULE__{} = lang, inputs, %{stream: %{}} = opts, context) do
    if Map.get(context, :phase) == own_phase(opts.direction) do
      with {:ok, json} <- stream_env(opts, context, Inputs.view(inputs)),
           {:ok, state} <- RecordFilter.new(lang, opts, context, json),
           do: {:stream, [], {RecordFilter, state}, []}
    else
      {:skip, :no_body}
    end
  end

  def call(%__MODULE__{} = lang, inputs, opts, context) do
    # Every wait on the way to the guest comes out of the step's time.
    started = System.monotonic_time(:millisecond)

    case own_body(inputs, opts, context) do
      {:ok, body} -> run(lang, inputs, opts, context, body, started)
      {:error, failure} -> failure
    end
  end

  # The step's own body, when it holds one: a binary or a `Plugin.Body`
  # handle (the plugin takes `body_handles:`), nil otherwise.
  defp own_body(inputs, %{direction: direction, reads_body: true}, context) do
    if Map.get(context, :phase) == own_phase(direction) do
      case Inputs.read(inputs, own_location(direction)) do
        {:ok, body} when is_binary(body) ->
          {:ok, body}

        {:ok, {_kind, _a} = body} ->
          {:ok, body}

        {:ok, {:file, _path, _size} = body} ->
          {:ok, body}

        {:ok, nil} ->
          {:ok, <<>>}

        :missing ->
          {:ok, <<>>}

        {:error, {:claim_refused, kind, message}} ->
          {:error, claim_refused(kind, message, context)}

        {:error, message} ->
          {:error, {:error, :script_error, "the body could not be read: #{message}"}}
      end
    else
      {:ok, nil}
    end
  end

  defp own_body(_inputs, _opts, _context), do: {:ok, nil}

  defp run(lang, inputs, opts, context, body, called_at) do
    view = Inputs.view(inputs)
    target = opts.target
    whole_body? = target == own_location(opts.direction)
    mode = if string_target?(target), do: :string, else: :value
    body_bytes = if body, do: Body.size(Body.wrap(body)), else: 0

    with {:ok, module, uses} <- module(lang, opts, less_time(context, called_at)),
         {:ok, frame} <- frame(opts, context, view, body, mode) do
      call = %{
        export: "alternera_run",
        frame: frame,
        body: body,
        body_bytes: body_bytes,
        mode: mode,
        called_at: called_at,
        module: module,
        uses: uses,
        carried: %{}
      }

      in_guest(lang, opts, context, call, fn result, state, run ->
        run =
          Map.merge(run, %{
            target: target,
            whole_body?: whole_body?,
            body: HostCalls.held_body(state, side(opts.direction)) || body,
            mode: mode
          })

        result |> settle(lang, opts, context, state, run) |> after_calls(state)
      end)
    else
      no_module -> not_run(no_module, lang, context)
    end
  end

  defp not_run({:failure, failure}, _lang, _context), do: failure

  defp not_run({:error, message}, lang, context) when is_binary(message) do
    warn(lang, context, "could not run: #{message}")
    {:error, :script_error, "the #{lang.name} module could not run the script: #{message}"}
  end

  # One call of the module's `call.export`, with what it brings claimed
  # against the held-bytes budget until `settle` has made the step's result
  # of it, given the runtime's result, the host state after it and what the
  # run came to.
  defp in_guest(lang, opts, context, call, settle) do
    case Host.claim_held_bytes(IO.iodata_length(call.frame) + claimed_body(call), 1) do
      {:ok, claim} ->
        try do
          # The module again, should its compiled form be gone, waited for
          # within what is left of the step's time by then.
          again = fn -> module_again(lang, opts, less_time(context, call.called_at)) end
          # After the waits for the body, a module compiled on a miss and
          # room in the budget: the guest gets what they left.
          context = less_time(context, call.called_at)
          limits = limits(opts, context, call.body_bytes)
          started = System.monotonic_time(:microsecond)
          host = host(opts, context, limits, call)
          # An enclosing language step's host time so far (this step runs
          # inside one of its host calls) is its own: set aside and given
          # back after this run.
          outer_host_us = take_host_us()

          {{result, stats, state}, host_us} =
            try do
              {Modules.call(call.module, again, call.export, call.frame, limits, host),
               take_host_us()}
            after
              # By the run's first state: a runtime that raised lost its last.
              HostCalls.close(host.state)
              # Nothing of it stays in the process when the runtime raised.
              take_host_us()
              put_host_us(outer_host_us)
            end

          elapsed = System.monotonic_time(:microsecond) - started
          note_guest_time(stats, elapsed, host_us)
          settle.(result, state, %{limits: limits, stats: stats, elapsed: elapsed})
        after
          Host.release_held_bytes(claim)
        end

      {:error, kind, message} ->
        claim_refused(kind, message, context)
    end
  end

  # A body held beside the frame is claimed with it; a batch's text is in it.
  defp claimed_body(%{body: nil}), do: 0
  defp claimed_body(%{body_bytes: bytes}), do: bytes

  @doc """
  One batch of a Stream step (`PluginWasmFramework.RecordFilter`): `frame`
  (`Frame.batch_request/1`) through the module's `alternera_records`, with
  the step's time left as `context` gives it, a claim on the held-bytes
  budget for as long as it runs and a memory limit by the frame's size.

  `carried` is what the stream's earlier batches left: what they read from
  secret stores, which a later failure must not quote, and how much they
  logged. `{:ok, batch, run}` with the next `carried` in `run` and the
  guest's memory and its limit, or the step's failure.
  """
  @spec batch(t(), map(), map(), iodata(), map()) ::
          {:ok, Frame.batch(), %{carried: map(), memory: {non_neg_integer(), pos_integer()}}}
          | {:error, atom() | String.t(), String.t()}
  def batch(lang, opts, context, frame, carried) do
    called_at = System.monotonic_time(:millisecond)

    with {:ok, module, uses} <- module(lang, opts, context) do
      call = %{
        export: "alternera_records",
        frame: frame,
        body: nil,
        body_bytes: IO.iodata_length(frame),
        mode: :string,
        called_at: called_at,
        module: module,
        uses: uses,
        carried: carried
      }

      in_guest(lang, opts, context, call, &batch_settled(&1, lang, opts, context, &2, &3))
    else
      no_module -> not_run(no_module, lang, context)
    end
    |> batch_result()
  end

  # The reply is not claimed while it is read, as a whole body's is: its
  # output goes on to the client as it is.
  defp batch_settled({:ok, reply}, lang, opts, context, state, run) do
    case Frame.decode_batch(reply) do
      {:batch, batch} ->
        carried = Map.take(state, [:marks, :logged, :dropped_logs])
        memory = {run.stats.memory_bytes, run.limits.memory_bytes}
        {:ok, batch, %{carried: carried, memory: memory}}

      {:error, message} ->
        unreadable(lang, context, message)

      answer when answer == :allocation_refused or elem(answer, 0) not in [:returned, :nothing] ->
        replied(answer, lang, opts, context, state, run)

      _returned ->
        unreadable(lang, context, "no batch")
    end
  end

  defp batch_settled(failure, lang, opts, context, state, run),
    do: settle(failure, lang, opts, context, state, run)

  # A filter's failure has no more than a type and a message: the response
  # is on its way, so there is no status to answer with.
  defp batch_result({:error, type, message, _extra}), do: {:error, type, message}
  defp batch_result(result), do: result

  # A Stream script's env, without the variables and the steps' outputs when
  # its source does not name them: it goes along with every batch.
  defp stream_env(opts, context, view) do
    unnamed = Enum.reject(["vars", "steps"], &String.contains?(opts.source, &1))
    env = opts |> env(context, view, nil, :string) |> Map.drop(unnamed)

    case Jason.encode(env) do
      {:ok, json} ->
        {:ok, json}

      {:error, error} ->
        {:error, :script_error,
         "the exchange holds what JSON cannot: #{Exception.message(error)}"}
    end
  end

  defp module(%__MODULE__{step_module?: true} = lang, %{step_module: step_module}, context) do
    tenant_id = Map.get(context, :tenant_id)
    plugin_id = lang.plugin.__plugin__().id
    digest = step_module.digest
    read = fn -> tenant_bytes(tenant_id, plugin_id, digest) end

    wait = compile_wait(context)

    with :ok <- owned(lang, tenant_id, plugin_id, digest, context) do
      case UploadedModules.fetch(digest, read, %{tenant_id: tenant_id, wait_ms: wait}) do
        {:ok, entry} ->
          {:ok, entry.module, {entry.uses, step_module.bindings}}

        :not_ready ->
          warn(lang, context, "module sha256:#{digest} was not compiled in time")

          {:failure,
           {:error, :module_not_ready,
            "the module was still being compiled after #{wait} ms; " <>
              "the next request runs it once it is ready"}}

        {:error, message} ->
          {:error, "the uploaded module sha256:#{digest} is not available (#{message})"}
      end
    end
  end

  # Compiled when its package started (`Modules.load/2`), so this waits only
  # when that failed or the compiled file is gone.
  defp module(lang, _opts, context) do
    wait = compile_wait(context)

    case Modules.load_within(lang.module_path, wait) do
      {:ok, module} ->
        {:ok, module, nil}

      :not_ready ->
        warn(lang, context, "could not run: its language module was not compiled in time")

        {:failure,
         {:error, :module_not_ready,
          "the #{lang.name} module was still being compiled after #{wait} ms; " <>
            "the next request runs it once it is ready"}}

      {:error, message} ->
        {:error, "the language module is not available (#{message})"}
    end
  end

  # The run's module again, when its compiled form was gone.
  defp module_again(lang, opts, context) do
    case module(lang, opts, context) do
      {:ok, module, _uses} -> {:ok, module}
      not_available -> not_available
    end
  end

  # Whether the step's tenant stored the file: asked once per node and
  # remembered, never answered by the compiled cache, which is shared.
  defp owned(lang, tenant_id, plugin_id, digest, context) do
    if UploadedModules.owned?(tenant_id, digest) do
      :ok
    else
      case is_binary(tenant_id) && Files.info(tenant_id, plugin_id, digest) do
        {:ok, _info} ->
          UploadedModules.own(tenant_id, digest)

        error ->
          if match?({:error, _message}, error),
            do: Logger.error("Could not look up module sha256:#{digest}: #{inspect(error)}")

          warn(lang, context, "module sha256:#{digest} is not stored for this tenant")

          {:failure,
           {:error, :module_not_found,
            "the module sha256:#{digest} is not stored for this tenant; upload it into the step again"}}
      end
    end
  end

  defp tenant_bytes(tenant_id, plugin_id, digest) do
    case Files.bytes(tenant_id, plugin_id, digest) do
      {:ok, bytes} -> {:ok, bytes}
      :not_found -> {:error, "no such module is stored"}
      {:error, message} -> {:error, "it could not be read (#{message})"}
    end
  end

  # How long a step waits for its module to compile: the step's time
  # left less the margin, so the step still answers in time, at most
  # `UploadedModules.compile_wait_ms/0`.
  defp compile_wait(context) do
    case Map.get(context, :time_left_ms) do
      ms when is_integer(ms) ->
        ms |> Kernel.-(@deadline_margin_ms) |> max(1) |> min(UploadedModules.compile_wait_ms())

      _none ->
        UploadedModules.compile_wait_ms()
    end
  end

  # The context with the time left now, of what was left at `called_at`.
  defp less_time(%{time_left_ms: ms} = context, called_at) when is_integer(ms) do
    spent = System.monotonic_time(:millisecond) - called_at
    %{context | time_left_ms: max(ms - spent, 1)}
  end

  defp less_time(context, _called_at), do: context

  defp side(:request), do: :request
  defp side(:response), do: :response

  # The runtime's limits: the step's time left less the margin a
  # runtime's timeout needs, and the memory setting on this body.
  defp limits(opts, context, body_bytes) do
    time_left = Map.get(context, :time_left_ms) || @default_time_ms

    timeout =
      if time_left > 2 * @deadline_margin_ms,
        do: time_left - @deadline_margin_ms,
        else: max(div(time_left, 2), 1)

    Map.merge(
      %{
        timeout_ms: timeout,
        # What is left of the margin for a runtime that does not answer,
        # with room to end the step in.
        grace_ms: max(div((time_left - timeout) * 3, 4), 1),
        memory_bytes: MemoryLimit.bytes(opts.memory, body_bytes),
        tenant: Map.get(context, :tenant_id),
        # A step of a called pipeline: its caller is half way through and
        # waits on it, so its guest starts as a resuming one.
        nested: Map.get(context, :call_depth, 0) > 0,
        # The guest's growth past a free floor is claimed against the
        # held-bytes budget, where the runtime sees it grow.
        claim: true,
        keep_as: keep_as(opts, context)
      },
      Map.get(context, :runtime_limits) || %{}
    )
  end

  # Whose instance a runtime may use again: the same tenant's, for the same
  # step with the same script. A guest shows a later call nothing of an
  # earlier one, but its memory still holds it. A call without a tenant
  # shares none.
  defp keep_as(opts, %{tenant_id: tenant_id} = context) when is_binary(tenant_id) do
    step = {tenant_id, Map.get(context, :pipeline_id), Map.get(context, :step)}
    :crypto.hash(:sha256, [:erlang.term_to_binary(step), opts.source])
  end

  defp keep_as(_opts, _context), do: nil

  defp frame(opts, context, view, body, mode) do
    Frame.request(opts.source, env(opts, context, view, body, mode))
  end

  defp host(opts, context, limits, call) do
    own = side(opts.direction)

    state =
      HostCalls.new(
        access: store_access(context),
        tenant_vars: Map.get(context, :tenant_vars),
        calls: if(calls_pipeline?(opts), do: Calls.start(context)),
        after_call: &after_call(&1, opts, context, call.mode),
        bodies: %{request: nil, response: nil} |> Map.put(own, call.body),
        own: own,
        max_value_bytes: limits.memory_bytes,
        deadline: System.monotonic_time(:millisecond) + limits.timeout_ms,
        context: context,
        uses: call.uses
      )
      |> struct!(call.carried)

    # Each host call is timed: it runs here, on the BEAM, so its work is in
    # the step's reductions and not in the guest's time outside them
    # (`note_guest_time/3`).
    %{
      state: state,
      call: fn op, arg, state -> host_timed(fn -> HostCalls.call(op, arg, state) end) end,
      body: fn which, offset, len, state ->
        host_timed(fn -> HostCalls.body(which, offset, len, state) end)
      end
    }
  end

  # A script is handed pipeline calls only when its source names
  # `pipeline`, so one that builds the name as it runs cannot reach them:
  # `inline?/1` promised by the source. A module the user uploaded has no
  # source to ask, and makes no promise.
  # A Stream script calls none: it would for every element.
  defp calls_pipeline?(%{stream: %{}}), do: false
  defp calls_pipeline?(%{step_module: step_module}) when step_module != nil, do: true
  defp calls_pipeline?(%{source: source}), do: names_pipeline?(source)

  defp names_pipeline?(source), do: String.contains?(source, "pipeline")

  # `store.list`, however the script reaches it.
  defp lists?(source), do: String.contains?(source, "store") and source =~ ~r/\blist\b/

  defp host_timed(fun) do
    started = System.monotonic_time(:microsecond)
    result = fun.()
    spent = System.monotonic_time(:microsecond) - started
    Process.put(@host_us, (Process.get(@host_us) || 0) + spent)
    result
  end

  defp take_host_us, do: Process.delete(@host_us) || 0

  defp put_host_us(0), do: :ok
  defp put_host_us(us), do: Process.put(@host_us, us) && :ok

  # The guest ran on its runtime's threads or in a process of its own, not
  # on the BEAM's schedulers, so the step's reductions leave it out: its
  # time is noted beside them (`Plugin.Provisional.Reductions.add_outside/2`).
  # The runtime's own `guest_us` when it reports one (the time the guest
  # held a slot), else the whole call less its host calls.
  defp note_guest_time(stats, elapsed, host_us) do
    guest_us =
      case stats do
        %{guest_us: us} when is_integer(us) -> us
        _none -> max(elapsed - host_us, 0)
      end

    Reductions.add_outside("WebAssembly", guest_us)
  end

  # A pipeline test run's script uses the run's private store, and writes
  # to it (`store_private?`); a request in an environment uses that
  # environment's stores (`store_tenant`); a preview or a dry run writes
  # nothing.
  defp store_access(context) do
    private? = Map.get(context, :store_private?) == true

    case Map.get(context, :store_tenant) || Map.get(context, :tenant_id) do
      tenant when is_binary(tenant) ->
        %{tenant_id: tenant, dry_run?: Map.get(context, :dry_run?) == true and not private?}

      _none ->
        nil
    end
  end

  # What the script reads from then on after a `pipeline.call`: the
  # exchange the call left, and the body the callee left in the step's own
  # phase.
  defp after_call(reply, opts, context, mode) do
    view = Map.get(reply, :view) || %{}
    current = Map.get(reply, :current)
    body = if is_binary(current), do: current

    context =
      if Map.has_key?(reply, :content_type),
        do: Map.put(context, :content_type, reply.content_type),
        else: context

    env = env(opts, context, view, body, mode)
    {Map.take(env, ["req", "res", "vars"]), body}
  end

  ## The env

  defp env(opts, context, view, body, mode) do
    {own, req, res} =
      case opts.direction do
        :request ->
          {"req", message(Map.get(view, :request), body, context, :request), nil}

        :response ->
          {"res", message(Map.get(view, :request), nil, %{}, :request),
           message(Map.get(view, :response), body, context, :response)}
      end

    %{
      "own" => own,
      "mode" => Atom.to_string(mode),
      "req" => with_facts(req, view),
      "res" => res,
      "vars" => Map.delete(Map.get(view, :vars) || %{}, Location.outer_key()),
      "steps" => Map.get(view, :steps) || %{},
      "input" => Map.get(view, :input) || %{},
      "context" => Map.get(view, :context) || %{},
      "err" => error_map(Map.get(context, :error))
    }
  end

  defp message(head, body, context, side) do
    headers = Location.headers(head)

    content_type =
      case Map.fetch(context, :content_type) do
        {:ok, value} when is_binary(value) -> value
        _none -> Map.get(headers, "content-type")
      end

    base = %{
      "headers" => headers,
      "content_type" => content_type,
      "body_size" => body && Body.size(Body.wrap(body))
    }

    case side do
      :request -> Map.put(base, "query", Location.query(head))
      :response -> Map.put(base, "status", head && Map.get(head, :status))
    end
  end

  defp with_facts(message, view) do
    request = Map.get(view, :request)

    Variables.request_facts()
    |> Enum.reduce(message, &Map.put(&2, Atom.to_string(&1), Variables.request_fact(&1, request)))
    |> Map.put("path_params", (request && Map.get(request, :path_params)) || %{})
  end

  defp error_map(nil), do: nil
  defp error_map(error), do: error |> Reads.error_map() |> Map.delete("pipeline_id")

  # A body, a header or a query parameter takes a string; a variable any
  # JSON value, the response status a number.
  defp string_target?(nil), do: false
  defp string_target?(%{in: kind}) when kind in [:vars, :outer, :context], do: false
  defp string_target?(%{in: :response_status}), do: false
  defp string_target?(_target), do: true

  ## The result

  # A reply past `@claim_reply_from` is claimed against the held-bytes
  # budget while it is decoded and written: the guest's growth claims went
  # back when the call ended, and the reply is a copy in the node.
  defp settle({:ok, reply}, lang, opts, context, state, run)
       when byte_size(reply) >= @claim_reply_from do
    case Host.claim_held_bytes(byte_size(reply), nil) do
      {:ok, claim} ->
        try do
          if byte_size(reply) >= Apart.from_bytes(),
            do: settle_apart(reply, lang, opts, context, state, run),
            else: decode_settle(reply, lang, opts, context, state, run)
        after
          Host.release_held_bytes(claim)
        end

      {:error, kind, message} ->
        warn(lang, context, "answered a reply the node had no room for: #{message}")
        claim_refused(kind, message, context)
    end
  end

  defp settle({:ok, reply}, lang, opts, context, state, run),
    do: decode_settle(reply, lang, opts, context, state, run)

  # The module was gone and could not be had again within the step's time.
  defp settle({:failure, failure}, _lang, _opts, _context, _state, _run), do: failure

  defp settle({:error, {:trap, message}}, lang, _opts, context, state, run) do
    text = message |> String.split("\n", parts: 2) |> hd() |> trap_text()
    text = SecretReads.withhold(text, state.marks)
    warn(lang, context, "stopped: #{text}")
    {:error, :script_error, "the script stopped: #{text}"} |> with_memory(run)
  end

  # The guest grew past what the held-bytes budget had room for: refused
  # as the application refuses its own claims.
  defp settle({:error, {:claim_refused, kind, message}}, lang, _opts, context, _state, _run) do
    warn(lang, context, "grew past the room the node had: #{message}")
    claim_refused(kind, message, context)
  end

  defp settle(:timeout, lang, _opts, context, _state, run) do
    warn(lang, context, "ran past its #{run.limits.timeout_ms} ms limit and was stopped")

    {:error, :timeout,
     "the script ran past its #{run.limits.timeout_ms} ms limit and was stopped"}
  end

  defp settle(:memory_limit, lang, opts, context, _state, run),
    do: memory_failure(lang, opts, context, run)

  defp settle_apart(reply, lang, opts, context, state, run) do
    until = state.deadline + run.limits.grace_ms
    settle = fn -> decode_settle(reply, lang, opts, context, state, run) end

    case Apart.run("A language step's reply", until, settle) do
      {:ok, result} -> result
      :timeout -> settle(:timeout, lang, opts, context, state, run)
      :crashed -> {:error, :script_error, "the script's answer could not be read"}
    end
  end

  defp decode_settle(reply, lang, opts, context, state, run) do
    case Frame.decode_reply(reply) do
      {:error, message} ->
        unreadable(lang, context, message)

      decoded ->
        decoded
        |> replied(lang, opts, context, state, run)
        |> with_memory(run)
    end
  end

  defp unreadable(lang, context, message) do
    warn(lang, context, "answered what the proxy cannot read: #{message}")

    {:error, :script_error,
     "the #{lang.name} module answered what the proxy cannot read: #{message}"}
  end

  # A trap's message as the runtime words it, without its frame list.
  defp trap_text(text) do
    case Regex.run(~r/wasm trap: ([^)]*)\)?/, text) do
      [_whole, reason] -> reason
      nil -> text
    end
  end

  defp replied(:allocation_refused, lang, opts, context, _state, run),
    do: memory_failure(lang, opts, context, run)

  defp replied({:returned, value, content_type, outputs}, lang, opts, context, state, run) do
    case returned_value(value, run.mode) do
      {:ok, value} ->
        value
        |> written(content_type, opts, run)
        |> put_values(value, outputs)
        |> mark_secret(state.marks, opts)

      {:error, message} ->
        warn(lang, context, "returned an unusable value: #{message}")
        {:error, :invalid_result, SecretReads.scrub(message, state.marks)}
    end
  end

  defp replied({:nothing, outputs}, _lang, opts, _context, state, _run) do
    {:skip, :no_result}
    |> put_values(nil, outputs)
    |> mark_secret(state.marks, opts)
  end

  # A `fail` with a type that is no error type, or a status that is no
  # HTTP status, is the script's error, as in Script: never coerced to
  # another type, nor its status dropped.
  defp replied({:failed, type, message, status, _outputs}, lang, _opts, context, state, _run) do
    message = SecretReads.scrub(message, state.marks)

    cond do
      not Error.valid_type?(type) ->
        shown =
          type |> SecretReads.withhold(state.marks) |> inspect(limit: 3, printable_limit: 70)

        failed_fail(
          lang,
          context,
          "the type must be 1 to 64 of a-z 0-9 _ -, starting with a letter or digit, got #{shown}"
        )

      status != nil and not (is_integer(status) and status in 100..599) ->
        shown =
          case status do
            {:invalid, text} -> text |> SecretReads.withhold(state.marks) |> inspect()
            n -> Integer.to_string(n)
          end

        failed_fail(
          lang,
          context,
          "the status must be a whole number from 100 to 599, got #{shown}"
        )

      status == nil ->
        {:error, SecretReads.scrub_type(type, state.marks), message, %{on_purpose: true}}

      true ->
        {:error, SecretReads.scrub_type(type, state.marks), message,
         %{status: status, on_purpose: true}}
    end
  end

  defp replied({:script_error, message, line, _outputs}, lang, _opts, context, state, _run) do
    text = message |> SecretReads.withhold(state.marks) |> then(&at_line(line, &1))
    warn(lang, context, "failed: #{text}")
    {:error, :script_error, text}
  end

  defp replied({:invalid_result, message, _outputs}, lang, _opts, context, state, _run) do
    message = SecretReads.scrub(message, state.marks)
    warn(lang, context, "returned an unusable value: #{message}")
    {:error, :invalid_result, message}
  end

  # A host call's failure the script did not handle: its type, scrubbed
  # (`HostCalls` scrubbed its message when it failed).
  defp replied({:host_error, type, message, _outputs}, lang, _opts, context, state, _run) do
    type = SecretReads.scrub_type(type, state.marks)
    type = if Error.valid_type?(type), do: type, else: "failed"
    message = SecretReads.scrub(message, state.marks)
    warn(lang, context, "failed on a host call: #{type}: #{message}")
    {:error, type, message}
  end

  defp memory_failure(lang, opts, context, run) do
    used = MemoryLimit.usage(run.stats.memory_bytes, run.limits.memory_bytes)

    # Flat does not follow the body, so a body larger than it was set
    # for ends here; Body × is the setting for bodies that vary.
    {applied, advice} =
      case opts.memory do
        {:flat, _mib} = flat ->
          {MemoryLimit.describe(flat),
           "raise the step's Memory limit, or pick Body × so the limit grows with the body"}

        body ->
          {"#{MemoryLimit.describe(body)}, #{div(run.limits.memory_bytes + 1_048_575, 1_048_576)} MiB on this #{if opts.stream, do: "part of the body", else: "body"}",
           "raise the step's Memory limit"}
      end

    message =
      "the script went over its memory limit (#{applied}) and was stopped; #{advice}"

    warn(lang, context, "went over its memory limit (#{used}) and was stopped")
    {:error, :memory_limit, message}
  end

  # A string target takes a string: raw bytes, or a JSON string. A value
  # target takes any JSON value; raw bytes are a string.
  defp returned_value({:raw, bytes}, _mode), do: {:ok, bytes}
  defp returned_value({:json, value}, :value), do: {:ok, value}
  defp returned_value({:json, value}, :string) when is_binary(value), do: {:ok, value}

  defp returned_value({:json, value}, :string),
    do:
      {:error,
       "a body, a header or a query parameter takes a string; the script returned #{kind(value)}: encode it as JSON text first"}

  defp kind(value) when is_map(value) or is_struct(value, Jason.OrderedObject), do: "an object"
  defp kind(value) when is_list(value), do: "an array"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(value) when is_boolean(value), do: "a boolean"
  defp kind(nil), do: "null"

  # The write of the value to its place (unless a To row writes it, or it
  # is the whole body unchanged), and beside a whole body its content type.
  defp written(value, content_type, opts, run) do
    type = written_type(content_type, opts, run)
    type_write = if type, do: [{content_type_header(run.target.in), type}], else: []
    {:ok, value_write(value, opts, run) ++ type_write, written_summary(type, run)}
  end

  defp value_write(_value, %{target_row?: true}, _run), do: []
  defp value_write(_value, _opts, %{target: nil}), do: []

  defp value_write(value, _opts, run) do
    if run.whole_body? and same_body?(value, run.body), do: [], else: [{run.target, value}]
  end

  # A content type counts beside a whole body (an answer's response body
  # included); with any other target it is ignored.
  defp written_type(type, opts, run) when is_binary(type) and type != "" do
    if run.whole_body? or (opts.answer? and run.target == %{in: :response_body, path: nil}),
      do: type
  end

  defp written_type(_type, _opts, _run), do: nil

  defp written_summary(type, run) do
    summary = %{time_us: run.elapsed}

    summary =
      if run.target && not run.whole_body?,
        do: Map.put(summary, :target, Location.describe(run.target)),
        else: summary

    if type, do: Map.put(summary, :content_type, type), else: summary
  end

  defp same_body?(value, body) when is_binary(body), do: value == body
  defp same_body?(value, {:inline, body}), do: value == body
  defp same_body?(_value, _body), do: false

  # What the script returned and set in `outputs` are the step's `body` and
  # `outputs` outputs.
  defp put_values(result, returned, outputs) do
    values =
      %{}
      |> then(&if(is_nil(returned), do: &1, else: Map.put(&1, "body", returned)))
      |> then(&if(outputs == %{}, do: &1, else: Map.put(&1, "outputs", outputs)))

    case result do
      _result when values == %{} -> result
      {:ok, writes, summary} -> {:ok, writes, summary, %{outputs: values}}
      {:skip, _reason} -> {:ok, [], %{}, %{outputs: values}}
      other -> other
    end
  end

  # After a read from a secret store every place the step wrote is marked:
  # the variables, context names and outer parameters its target and To
  # rows write, and its `body` and `outputs` outputs.
  defp mark_secret(result, marks, opts) do
    if SecretReads.read?(marks), do: marked(result, opts), else: result
  end

  defp marked({:ok, writes, summary}, opts), do: {:ok, writes, secret_summary(summary, opts)}

  defp marked({:ok, writes, summary, extra}, opts),
    do: {:ok, writes, secret_summary(summary, opts), extra}

  defp marked(result, _opts), do: result

  defp secret_summary(summary, opts) do
    mark = Store.secret_mark()

    vars =
      for %{in: kind} = to <- [opts.target | Enum.map(opts.outputs, & &1.to)],
          kind in [:vars, :context, :outer],
          into: %{},
          do: {Location.mark_key(to), mark}

    summary
    |> Map.put(:secret_outputs, true)
    |> Map.update(:header_vars, vars, &Map.merge(&1, vars))
    |> Map.put(:header_outputs, %{"body" => mark, "outputs" => mark})
  end

  defp with_memory({:ok, writes, summary}, run), do: {:ok, writes, memory_summary(summary, run)}

  defp with_memory({:ok, writes, summary, extra}, run),
    do: {:ok, writes, memory_summary(summary, run), extra}

  defp with_memory(result, _run), do: result

  defp memory_summary(summary, run),
    do:
      Map.put(
        summary,
        :memory,
        MemoryLimit.usage(run.stats.memory_bytes, run.limits.memory_bytes)
      )

  # What the calls left joins the result as `calls`: the runner goes on
  # from the exchange after them. A skip after a call that changed
  # nothing stays a skip.
  defp after_calls(result, %{called?: true, calls: calls}) do
    case result do
      {:error, _type, _message} = error -> error
      {:error, _type, _message, _extra} = error -> error
      {:skip, _reason} -> {:ok, [], %{}, %{calls: calls}}
      {:ok, writes, summary} -> {:ok, writes, summary, %{calls: calls}}
      {:ok, writes, summary, extra} -> {:ok, writes, summary, Map.put(extra, :calls, calls)}
    end
  end

  defp after_calls(result, _state), do: result

  defp failed_fail(lang, context, why) do
    warn(lang, context, "called fail wrongly: #{why}")
    {:error, :script_error, "fail: #{why}"}
  end

  # A refused claim answered as the application answers its own.
  defp claim_refused(kind, message, context) do
    {type, extras} = Map.pop!(Host.claim_refusal(kind, Map.get(context, :phase)), :type)
    {:error, type, message, extras}
  end

  defp failure_text({:error, {:trap, message}}), do: trap_text(message)
  defp failure_text(other), do: inspect(other)

  # `what` carries text the guest chose (its error message, a host call's
  # failure, a value it returned), so it is cut and kept on one line as the
  # `log` host call's text is: a script cannot forge a log line or write
  # megabytes into one by failing.
  defp warn(lang, context, what) do
    Logger.warning(
      "#{lang.name} step #{Map.get(context, :step)} of pipeline #{inspect(Map.get(context, :pipeline_name))} " <>
        "(#{Map.get(context, :pipeline_id)}), tenant #{Map.get(context, :tenant_id)}, " <>
        "#{Map.get(context, :phase)}: the script #{LogText.line(what, @max_warning_bytes)}"
    )
  end
end
