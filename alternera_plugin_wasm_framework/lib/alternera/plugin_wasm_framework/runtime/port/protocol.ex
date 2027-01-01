defmodule Alternera.PluginWasmFramework.Runtime.Port.Protocol do
  @moduledoc """
  The frames between the node and `alternera_wasm_host serve`, over the
  port with `{:packet, 4}`. A frame is one tag byte and fixed
  little-endian fields, then bytes to its end. The framework's own frames
  (`PluginWasmFramework.Frame`) travel inside as bytes.

  Node to host: `H` hello; `L` load (digest, flags: pinned 1, compiled
  without time checks 2; the compiled file's path); `U` unload; `C` call
  (digest, flags, timeout ms, memory bytes, free bytes, export, label, input); `R` a host call's answer (1 and the reply,
  or 0: refused); `B` a body piece (1 and the bytes, or 0: no such body);
  `G` a growth answer (1 allowed, 0 refused); `X` cancel.

  Host to node: `h` hello (protocol, Wasmtime version, target); `l`
  loaded (0 and whether `_initialize` is exported, or 1 and why not);
  `c` a host call (op, arg); `b` a body read (which, offset, length);
  `g` growth (the bytes wanted in all); `r` the result (outcome, whether
  the instance was a kept one, the memory's size, then the reply or a trap's text).

  A call's label is 32 bytes, there when its flag is set: the host may keep
  the instance for the next call with the same label.

  The host speaks only to answer, and inside a call to ask: whoever owns
  the port reads every frame there is.
  """

  @version 3
  @pinned 1
  @unchecked 2
  @takes_input 1
  @labelled 2

  @outcomes %{0 => :ok, 1 => :trap, 2 => :timeout, 3 => :memory_limit, 4 => :not_loaded}

  @doc "The protocol version this side speaks."
  @spec version() :: pos_integer()
  def version, do: @version

  @spec hello() :: binary()
  def hello, do: "H"

  @doc "Decodes an `h` frame."
  @spec decode_hello(binary()) ::
          {:ok, %{protocol: non_neg_integer(), wasmtime: String.t(), target: String.t()}}
          | :error
  def decode_hello(<<"h", protocol::little-16, len, wasmtime::binary-size(len), target::binary>>),
    do: {:ok, %{protocol: protocol, wasmtime: wasmtime, target: target}}

  def decode_hello(_other), do: :error

  @doc "A load of a compiled module (`t:PluginWasmFramework.Runtime.Port.t/0`)."
  @spec load(struct(), boolean()) :: iodata()
  def load(%{raw: <<_::binary-size(32)>> = raw} = module, pinned?) do
    flags = if pinned?, do: @pinned, else: 0
    flags = if module.time_checks?, do: flags, else: flags + @unchecked
    ["L", raw, flags, module.path]
  end

  @spec call(binary(), String.t(), iodata() | :none, map(), non_neg_integer()) :: iodata()
  def call(<<_::binary-size(32)>> = raw, export, input, limits, free) do
    label = Map.get(limits, :keep_as)
    flags = if input == :none, do: 0, else: @takes_input
    flags = if label, do: flags + @labelled, else: flags
    input = if input == :none, do: [], else: input

    [
      "C",
      raw,
      flags,
      <<limits.timeout_ms::little-32, limits.memory_bytes::little-64, free::little-64,
        byte_size(export)::little-16>>,
      export,
      label || [],
      input
    ]
  end

  @doc "A host call's answer: the guest-facing reply, or a refusal."
  @spec host_reply(iodata() | :refused) :: iodata()
  def host_reply(:refused), do: <<"R", 0>>
  def host_reply(reply), do: ["R", 1, reply]

  @spec body(binary() | :none) :: iodata()
  def body(:none), do: <<"B", 0>>
  def body(bytes), do: ["B", 1, bytes]

  @spec grow(boolean()) :: binary()
  def grow(true), do: <<"G", 1>>
  def grow(false), do: <<"G", 0>>

  @spec cancel() :: binary()
  def cancel, do: "X"

  @doc "A frame from the host, decoded."
  @spec decode(binary()) ::
          {:host_call, String.t(), binary()}
          | {:body_read, :request | :response, non_neg_integer(), non_neg_integer()}
          | {:grow, non_neg_integer()}
          | {:result, atom(), boolean(), non_neg_integer(), binary()}
          | {:loaded, boolean()}
          | {:load_failed, String.t()}
          | {:unknown, binary()}
  def decode(<<"c", len::little-32, op::binary-size(len), arg::binary>>),
    do: {:host_call, op, arg}

  def decode(<<"b", which, offset::little-64, len::little-32>>),
    do: {:body_read, if(which == 1, do: :response, else: :request), offset, len}

  def decode(<<"g", want::little-64>>), do: {:grow, want}

  def decode(<<"r", kind, reused, memory::little-64, payload::binary>>),
    do: {:result, Map.get(@outcomes, kind, :trap), reused == 1, memory, payload}

  def decode(<<"l", 0, initialize>>), do: {:loaded, initialize == 1}
  def decode(<<"l", 1, reason::binary>>), do: {:load_failed, reason}
  def decode(other), do: {:unknown, other}

  @doc """
  Sends `frame`; `:closed` when the port is (the host died, or was killed by
  another call on it). A host that has not read what it was sent before makes
  the port busy, and an ordinary write would then suspend the caller for as
  long as that lasts: this one waits until `deadline` (monotonic ms) and
  answers `:timeout`, the frame not sent.
  """
  @spec send_frame(port(), iodata(), integer()) :: :ok | :closed | :timeout
  def send_frame(port, frame, deadline) do
    cond do
      Port.command(port, frame, [:nosuspend]) ->
        :ok

      now() >= deadline ->
        :timeout

      true ->
        Process.sleep(1)
        send_frame(port, frame, deadline)
    end
  rescue
    ArgumentError -> :closed
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Loads a compiled module into the port this process owns and waits for
  the answer, at most `timeout` ms. `{:no_answer, reason}` when none came
  in time: the host may still answer, so the process must not serve
  another call.
  """
  @spec load_into(port(), struct(), boolean(), non_neg_integer()) ::
          :ok | {:error, String.t()} | {:no_answer, String.t()}
  def load_into(port, module, pinned?, timeout \\ 30_000) when is_integer(timeout) do
    case send_frame(port, load(module, pinned?), now() + timeout) do
      :ok -> loaded(port, timeout)
      :closed -> {:error, "the host's port is closed"}
      :timeout -> {:no_answer, "the host read nothing for #{timeout} ms"}
    end
  end

  defp loaded(port, timeout) do
    receive do
      {^port, {:data, <<"l", _::binary>> = frame}} ->
        case decode(frame) do
          {:loaded, _initialize?} -> :ok
          {:load_failed, reason} -> {:error, reason}
        end

      {^port, {:exit_status, status}} ->
        {:error, "the host exited with status #{status}"}

      # For an owner that monitors the port (`Runtime.Port`).
      {:DOWN, _monitor, :port, ^port, _reason} ->
        {:error, "the host's port closed"}

      # Only for an owner that traps exits (the pool's starter).
      {:EXIT, ^port, reason} ->
        {:error, "the host's port closed (#{inspect(reason)})"}
    after
      timeout -> {:no_answer, "the host did not answer a load within #{timeout} ms"}
    end
  end
end
