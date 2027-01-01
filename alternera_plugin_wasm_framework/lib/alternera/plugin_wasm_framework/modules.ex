defmodule Alternera.PluginWasmFramework.Modules do
  @moduledoc """
  The node's compiled language modules, one per module digest (SHA-256 of
  the `.wasm` bytes), kept in `:persistent_term`: compiling an interpreter
  takes 150 to 500 ms, so it happens once per node, when the language
  plugin's package starts (`load/2` from its application's `start/2`),
  not on the first request. A call finds its module by digest
  (`fetch/1`); a module not loaded yet is compiled then, once.

  A new build of a language is a new file with a new digest. A digest's
  entry is replaced only when its runtime no longer holds what it
  prepared (`usable?/1`: `Runtime.Port`'s compiled file, removed from
  under the node by a cleaner of the temporary directory): the next
  `load/2` or `prepare/2` compiles it again, and preloads it again. The
  call that found out does so itself and runs (`call/7`).
  `load/2` also remembers the entry by path, so a step's call does not
  read and hash the file each time; a file replaced in place is picked up
  when the node restarts. Two processes that miss at
  the same moment compile once: the second waits for the first's entry.
  """

  alias Alternera.PluginWasmFramework.Modules.Loads
  alias Alternera.PluginWasmFramework.Runtime

  require Logger

  @typedoc "A loaded module: its digest and what the runtime prepared."
  @type t :: %{digest: String.t(), runtime: module(), prepared: term()}

  @doc """
  Compiles the module at `path` (once per node) and answers its entry.
  Logs and answers the error when the file cannot be read or compiled.
  """
  @spec load(Path.t(), module()) :: {:ok, t()} | {:error, String.t()}
  def load(path, runtime \\ Runtime.impl()) do
    # A step calls this on every run: after the first load the path finds
    # its entry without reading or hashing the file again.
    case loaded(path, runtime) do
      nil -> read(path, runtime)
      entry -> {:ok, entry}
    end
  end

  @doc """
  `load/2` that waits at most `wait_ms` for a module not yet compiled, or
  whose compiled file is gone: `:not_ready` after that, while the compile
  goes on for the calls that follow. A compile takes its own time, up to
  two minutes, and the step asking has less. Steps that miss together share
  one compile, and a failed one is not repeated at once (`Modules.Loads`).
  """
  @spec load_within(Path.t(), non_neg_integer(), module()) ::
          {:ok, t()} | {:error, String.t()} | :not_ready
  def load_within(path, wait_ms, runtime \\ Runtime.impl()) do
    case loaded(path, runtime) do
      nil -> Loads.load(path, runtime, wait_ms)
      entry -> {:ok, entry}
    end
  end

  defp loaded(path, runtime) do
    entry = :persistent_term.get({__MODULE__, :path, runtime, path}, nil)
    if entry != nil and usable?(entry), do: entry
  end

  @doc """
  Whether the runtime still holds what it prepared for `entry`
  (`Runtime` implementations with an `available?/1`; others always do).
  """
  @spec usable?(t()) :: boolean()
  def usable?(%{runtime: runtime, prepared: prepared}) do
    Code.ensure_loaded?(runtime)

    if function_exported?(runtime, :available?, 1),
      do: runtime.available?(prepared),
      else: true
  end

  @doc """
  Runs `export` of `entry`'s module (`c:Runtime.call/5`). When the runtime
  no longer holds what it prepared, asks `again` for the module, which
  compiles it, and runs that, once: the guest had not started. One gone
  again by then is a trap. A `{:failure, term}` from `again` is the
  answer, as it is.

  What the first try and `again` took comes out of the call's time, unless
  `full_time: true` gives the second run all of it: a save's check, which
  is short and which no request waits for, would else have none left after
  a slow compile.
  """
  @spec call(
          t(),
          (-> {:ok, t()} | {:error, String.t()} | {:failure, term()}),
          String.t(),
          iodata(),
          Runtime.limits(),
          Runtime.host(),
          full_time: boolean()
        ) :: {Runtime.result() | {:failure, term()}, Runtime.stats(), term()}
  def call(entry, again, export, input, limits, host, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    with {{:error, :module_gone}, stats, state} <-
           entry.runtime.call(entry.prepared, export, input, limits, host) do
      case again.() do
        {:ok, entry} ->
          spent =
            if opts[:full_time], do: 0, else: System.monotonic_time(:millisecond) - started

          limits = %{limits | timeout_ms: max(limits.timeout_ms - spent, 1)}

          with {{:error, :module_gone}, stats, state} <-
                 entry.runtime.call(entry.prepared, export, input, limits, host) do
            Logger.error("Language module #{entry.digest} was gone again once compiled")
            {{:error, {:trap, "the module's compiled file was removed twice"}}, stats, state}
          end

        {:failure, _failure} = failure ->
          {failure, stats, state}

        {:error, message} ->
          Logger.error("Language module #{entry.digest} could not be compiled again: #{message}")
          {{:error, {:trap, "the module is not available (#{message})"}}, stats, state}
      end
    end
  end

  defp read(path, runtime) do
    case File.read(path) do
      {:ok, wasm} ->
        with {:ok, entry} <- prepare(wasm, runtime, preparer(runtime)) do
          # A shipped language's module: every call of its plugin wants it.
          if function_exported?(runtime, :preload, 1), do: runtime.preload(entry.prepared)
          :persistent_term.put({__MODULE__, :path, runtime, path}, entry)
          {:ok, entry}
        end

      {:error, reason} ->
        message = "could not read the language module #{path}: #{:file.format_error(reason)}"
        Logger.error(message)
        {:error, message}
    end
  end

  # A file `load/2` reads is a package's own, never an upload
  # (`UploadedModules` keeps those).
  defp preparer(runtime) do
    if Code.ensure_loaded?(runtime) and function_exported?(runtime, :prepare_shipped, 1),
      do: :prepare_shipped,
      else: :prepare
  end

  @doc "Compiles `wasm` (once per node per digest) and answers its entry."
  @spec prepare(binary(), module()) :: {:ok, t()} | {:error, String.t()}
  def prepare(wasm, runtime \\ Runtime.impl()) when is_binary(wasm),
    do: prepare(wasm, runtime, :prepare)

  defp prepare(wasm, runtime, preparer) do
    digest = digest(wasm)

    case usable_entry(runtime, digest) do
      nil ->
        :global.trans(
          {key(runtime, digest), self()},
          fn -> compile_once(wasm, digest, runtime, preparer) end,
          [node()]
        )

      entry ->
        {:ok, entry}
    end
  end

  # Under the digest's lock: a process that waited on another's compile
  # finds its entry instead of compiling again.
  defp compile_once(wasm, digest, runtime, preparer) do
    case usable_entry(runtime, digest) do
      nil -> compile(wasm, digest, runtime, preparer)
      entry -> {:ok, entry}
    end
  end

  defp usable_entry(runtime, digest) do
    case :persistent_term.get(key(runtime, digest), nil) do
      nil ->
        nil

      entry ->
        if usable?(entry) do
          entry
        else
          Logger.warning(
            "The compiled form of language module #{String.slice(digest, 0, 12)} is gone; " <>
              "compiling it again"
          )

          nil
        end
    end
  end

  defp compile(wasm, digest, runtime, preparer) do
    started = System.monotonic_time(:millisecond)

    case apply(runtime, preparer, [wasm]) do
      {:ok, prepared} ->
        entry = %{digest: digest, runtime: runtime, prepared: prepared}
        :persistent_term.put(key(runtime, digest), entry)

        Logger.info(
          "Compiled language module #{String.slice(digest, 0, 12)} " <>
            "(#{byte_size(wasm)} bytes) in #{System.monotonic_time(:millisecond) - started} ms"
        )

        {:ok, entry}

      {:error, message} ->
        Logger.error("Could not prepare language module #{digest}: #{message}")
        {:error, message}
    end
  end

  @doc "The digest of `wasm`, lower-case hex SHA-256."
  @spec digest(binary()) :: String.t()
  def digest(wasm), do: :sha256 |> :crypto.hash(wasm) |> Base.encode16(case: :lower)

  defp key(runtime, digest), do: {__MODULE__, runtime, digest}
end
