defmodule Alternera.PluginWasmFramework.Runtime do
  @moduledoc """
  The WebAssembly runtime a language step runs its module on, as a
  behaviour, so the binding underneath can be replaced without touching
  anything above it. Nothing outside an implementation names the binding,
  its engine, epochs or fuel: callers speak in `t:limits/0` and
  `t:host/0`.

  `prepare/1` compiles a module once (`PluginWasmFramework.Modules` keeps
  the result per node). `call/5` runs one export of it with the call's
  limits, in an instance **nothing of another call can be seen in**: a fresh
  one, or one its guest promised clean after a call with the same `keep_as`
  (below). The implementation is configured under `:runtime`:

      config :alternera_plugin_wasm_framework, runtime: :port   # or :wasmex

  `Runtime.Port`, guests in OS processes of the package's own host
  program, is the default; `Runtime.Wasmex` (wasmex, a NIF in the node)
  is the other. Both answer the same results for the same module and
  input. The package's application settles which one when it starts
  (`resolve/0`).

  ## A call

  `input` is written into the guest through its `alternera_alloc` export
  and the export is called with its pointer and length; the export answers
  `(ptr << 32) | len` of its reply, which is read back. Host calls the
  guest makes on the way (`alternera.host_call`, `alternera.body_read`;
  `c_src/alternera_guest.h`) are served by `host` **in the process that
  called `call/5`**, so a host function may use what lives there (a
  `pipeline.call` runs the pipeline in the request's process).

  The result is one of:

    * `{:ok, reply}`: the export's reply bytes;
    * `{:error, {:trap, message}}`: the guest trapped (a fault, an
      unreachable, a host call that failed at the runtime's level);
    * `:timeout`: the call ran past `timeout_ms` and was interrupted;
    * `:memory_limit`: the guest could not even start or take its input
      within `memory_bytes`;
    * `{:error, :module_gone}`: the runtime no longer holds what
      `prepare/1` made (`Runtime.Port`'s compiled file, removed from under
      the node), and the guest did not start: the module must be prepared
      again. `Modules.call/7` does, so a step never sees it;
    * `{:error, {:claim_refused, kind, message}}`: the call asked to have
      its guest's growth claimed (`claim: true` in its limits) and the
      application's held-bytes budget refused a claim
      (`Plugin.Host.claim_held_bytes/2`; `kind` is `:busy` or `:size`).
      `Runtime.Port` claims the guest's growth as it happens;
      `Runtime.Wasmex`, which cannot see it grow, claims the whole limit
      past the free floor before the guest starts.

  A refusal inside the call (the guest's allocator got no memory) is not
  a runtime result: the guest reports it in its reply frame
  (`PluginWasmFramework.Frame`). A guest whose language aborts on a
  refused allocation (Rust's does) traps instead; when it exports
  `alternera_allocation_refused` and that answers 1 after the trap, the
  result is `:memory_limit`. Beside the result comes what the call
  used (`t:stats/0`): the guest's memory at the end of the call, which is
  its peak, since WebAssembly memory only grows.
  """

  require Logger

  # Named by attributes, not aliases: an alias `Port` here would hide
  # Elixir's own `Port` module in this one.
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Pool

  @app :alternera_plugin_wasm_framework
  @port_runtime Alternera.PluginWasmFramework.Runtime.Port
  @wasmex_runtime Alternera.PluginWasmFramework.Runtime.Wasmex

  @typedoc """
  What one call may use: wall-clock milliseconds and bytes of guest
  memory, optionally the `tenant` the call runs for, which the node's
  limit on guests running at once shares its slots between
  (`PluginWasmFramework.Slots`; a call with none counts under `nil`),
  `grace_ms`: how long past `timeout_ms` the caller can wait for a runtime
  that does not answer before it must have given up (`Runtime.Port`), and
  `claim`: whether the guest's memory past a free floor is claimed against
  the application's held-bytes budget as it grows (default false), and
  `keep_as`: a 32-byte label under which the runtime may keep the call's
  instance for the next call with the same one, when the guest promises
  that nothing of this call reaches it (`alternera_reset`,
  `c_src/alternera_guest.h`). `Runtime.Port` does; `Runtime.Wasmex` starts
  a fresh instance for every call.
  """
  @type limits :: %{
          required(:timeout_ms) => pos_integer(),
          required(:memory_bytes) => pos_integer(),
          optional(:tenant) => term(),
          optional(:grace_ms) => pos_integer(),
          optional(:claim) => boolean(),
          optional(:keep_as) => <<_::256>>
        }

  @typedoc """
  What serves the guest's host calls, in the calling process, threading
  `state` from one host call to the next:

    * `call`: `(op, arg, state) -> {{:ok, answer} | {:error, type,
      message}, state}`, for `alternera.host_call`; `answer` is the
      operation's JSON text;
    * `body`: `(which, offset, len, state) -> {binary | :none, state}`, for
      `alternera.body_read`; `which` is `:request` or `:response`, and
      `:none` says the step holds no such body.

  `call/5` answers the last state beside its result.
  """
  @type host :: %{
          state: term(),
          call: (String.t(), binary(), term() ->
                   {{:ok, iodata()} | {:error, String.t(), String.t()}, term()}),
          body: (:request | :response, non_neg_integer(), non_neg_integer(), term() ->
                   {binary() | :none, term()})
        }

  @type result ::
          {:ok, binary()}
          | {:error, {:trap, String.t()}}
          | {:error, {:claim_refused, :busy | :size, String.t()}}
          | {:error, :module_gone}
          | :timeout
          | :memory_limit

  @typedoc """
  What a call used: `memory_bytes`, the guest's memory at its end (its
  peak), `reused`, whether it ran in an instance kept from an earlier call
  (`keep_as` in its limits), and optionally `guest_us`, the wall-clock microseconds the guest
  itself ran, outside the BEAM's schedulers: not waiting for a slot, nor
  while the calling process served one of its host calls. A runtime that
  does not say is taken to have run the guest for the whole call less its
  host calls (`PluginWasmFramework.Language`).
  """
  @type stats :: %{
          required(:memory_bytes) => non_neg_integer(),
          optional(:reused) => boolean(),
          optional(:guest_us) => non_neg_integer()
        }

  @doc "Compiles `wasm` once, for any number of calls."
  @callback prepare(wasm :: binary()) :: {:ok, term()} | {:error, String.t()}

  @doc """
  `c:prepare/1` for a module a package ships, a language's interpreter: code
  the operator installed, as the node's own is, whose scripts are the
  tenants'. A runtime may leave out what it guards an uploaded module with
  (`Runtime.Port`: the time checks in compiled code), as long as a script
  still ends at its time and stays in its memory.
  """
  @callback prepare_shipped(wasm :: binary()) :: {:ok, term()} | {:error, String.t()}

  @doc "Runs `export` of a prepared module on `input` in an instance no other call can have left anything in."
  @callback call(
              prepared :: term(),
              export :: String.t(),
              input :: iodata(),
              limits(),
              host()
            ) :: {result(), stats(), host_state :: term()}

  @doc "How many guests may run at once on this node (`Slots`)."
  @callback max_running() :: pos_integer()

  @doc """
  Says that `prepared` is a shipped language's module, wanted by every
  call of its plugin: a runtime may keep it ready (`Runtime.Port` loads it
  into each of its processes as they start).
  """
  @callback preload(prepared :: term()) :: :ok

  @doc "Says that `prepared` will not be called again, so what it holds can go."
  @callback discard(prepared :: term()) :: :ok

  @optional_callbacks prepare_shipped: 1, preload: 1, discard: 1

  @doc """
  The configured implementation: the application env's `:runtime`, a
  module or one of its short names, `:port` (the default) or `:wasmex`,
  which the proxy's configuration and the load harness use, so they name
  no module of this package. Read on every call: a change takes effect at
  the next call, each runtime keeping its own compiled modules. The
  package's application sets it when it starts (`resolve/0`), so the
  default here is only what a caller sees before that.
  """
  @spec impl() :: module()
  def impl do
    case Application.get_env(@app, :runtime, :port) do
      port when port in [:port, nil] -> @port_runtime
      :wasmex -> @wasmex_runtime
      module when is_atom(module) -> module
    end
  end

  @doc """
  Settles the runtime once, as the package's application starts, before
  anything sizes itself by it (`Slots`, the port pool), and puts it in
  the application env's `:runtime`:

    1. the `:runtime` the application env already names, the
       configuration's choice;
    2. else the `ALTERNERA_WASM_RUNTIME` environment variable, `port` or
       `wasmex`;
    3. else the port runtime when its host program starts and speaks this
       node's protocol (`Runtime.Port.Pool.probe/0`), and wasmex when it
       does not, with a warning that says why and where the program was
       looked for.

  A runtime that was asked for, by the env or the variable, is never
  swapped: the port runtime asked for without a host program that serves
  raises, and so does a `:runtime` that names neither short name nor a
  module implementing this behaviour, and the node does not start,
  rather than failing every step. The choice is logged once.

  What it chose by default (3) is remembered as such (`:resolved_runtime`),
  so a later call, as the application starts again in the same VM, settles
  afresh rather than taking its own earlier choice for the configuration's.
  """
  @spec resolve() :: module()
  def resolve do
    {runtime, asked} =
      case configured() do
        nil -> from_variable(System.get_env("ALTERNERA_WASM_RUNTIME"))
        configured -> {configured, "the configuration"}
      end

    impl = settle(runtime, asked)
    Application.put_env(@app, :runtime, impl)
    Application.put_env(@app, :resolved_runtime, {impl, if(asked, do: :asked, else: :default)})
    impl
  end

  # The `:runtime` env, unless it is what an earlier `resolve/0` chose by
  # default and nothing has set it since.
  defp configured do
    runtime = Application.get_env(@app, :runtime)

    case Application.get_env(@app, :resolved_runtime) do
      {^runtime, :default} -> nil
      _other -> runtime
    end
  end

  defp from_variable(nil), do: {nil, nil}
  defp from_variable(""), do: {nil, nil}
  defp from_variable("port"), do: {:port, "ALTERNERA_WASM_RUNTIME"}
  defp from_variable("wasmex"), do: {:wasmex, "ALTERNERA_WASM_RUNTIME"}

  defp from_variable(other) do
    message = "ALTERNERA_WASM_RUNTIME must be port or wasmex, got #{inspect(other)}"
    Logger.error(message)
    raise ArgumentError, message
  end

  defp settle(nil, nil) do
    case port_serves() do
      :ok ->
        log_choice(@port_runtime, "the default")
        @port_runtime

      {:error, reason} ->
        Logger.warning(
          "WebAssembly language steps run inside the node (wasmex), not on the " <>
            "default port runtime: #{reason}"
        )

        @wasmex_runtime
    end
  end

  defp settle(runtime, asked) do
    impl =
      case runtime do
        :port -> @port_runtime
        :wasmex -> @wasmex_runtime
        module when is_atom(module) -> runtime_module!(module, asked)
        other -> refuse!("#{asked} names #{inspect(other)} as the WebAssembly runtime")
      end

    with @port_runtime <- impl,
         {:error, reason} <- port_serves() do
      refuse!("The WebAssembly port runtime was asked for by #{asked}, but #{reason}")
    end

    log_choice(impl, asked)
    impl
  end

  # The binary is there and executable, then one process of it starts and
  # answers hello in this node's protocol.
  defp port_serves do
    with :ok <- Binary.available(), do: Pool.probe()
  end

  defp runtime_module!(module, asked) do
    if Code.ensure_loaded?(module) and function_exported?(module, :prepare, 1) and
         function_exported?(module, :call, 5) and function_exported?(module, :max_running, 0),
       do: module,
       else:
         refuse!(
           "#{asked} names #{inspect(module)} as the WebAssembly runtime, which is " <>
             "neither port nor wasmex nor a module implementing #{inspect(__MODULE__)}"
         )
  end

  defp refuse!(message) do
    Logger.error(message)
    raise message
  end

  defp log_choice(@port_runtime, asked) do
    Logger.info(
      "WebAssembly language steps run on the port runtime (#{asked}), " <>
        "host program #{Binary.path()}"
    )
  end

  defp log_choice(@wasmex_runtime, asked),
    do: Logger.info("WebAssembly language steps run inside the node, on wasmex (#{asked})")

  defp log_choice(module, asked),
    do: Logger.info("WebAssembly language steps run on #{inspect(module)} (#{asked})")

  @doc "A host that serves nothing: every host call fails and no body is held."
  @spec no_host() :: host()
  def no_host do
    %{
      state: nil,
      call: fn op, _arg, state ->
        {{:error, "unavailable", "#{op} is not available here"}, state}
      end,
      body: fn _which, _offset, _len, state -> {:none, state} end
    }
  end
end
