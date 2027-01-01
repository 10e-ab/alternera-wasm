defmodule Alternera.PluginWasmFramework.Test.OneHost do
  @moduledoc """
  One host process of a test's own, outside the pool, for what depends on
  which process a call reaches: an instance kept for the next call
  (`keep_as` in `t:PluginWasmFramework.Runtime.limits/0`). The calling
  process owns the port, which ends with it.
  """

  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Protocol

  @limits %{timeout_ms: 5_000, memory_bytes: 64 * 1_048_576}
  @env %{
    req: %{method: "POST", path: "/", headers: %{}, content_type: "application/json"},
    res: nil,
    vars: %{},
    steps: %{},
    input: %{},
    context: %{},
    err: nil,
    own: "req",
    mode: "string"
  }

  @type t :: %{port: port(), module: struct()}

  @doc """
  Starts a host process and loads the prepared module into it, as a shipped
  one unless `pinned: false`. The other options are the program's arguments.
  """
  @spec start(struct(), keyword()) :: t()
  def start(module, opts \\ []) do
    {pinned?, opts} = Keyword.pop(opts, :pinned, true)
    args = Binary.args() ++ Enum.flat_map(opts, fn {k, v} -> ["--#{k}", to_string(v)] end)

    port =
      Port.open({:spawn_executable, Binary.path()}, [
        :binary,
        {:packet, 4},
        :exit_status,
        :use_stdio,
        env: Binary.env(),
        args: ["serve" | args]
      ])

    :ok = Protocol.load_into(port, module, pinned?)
    %{port: port, module: module}
  end

  @doc """
  Runs `source` once. Options: `label` (a term; none keeps nothing), `body`,
  `body_after` (how many ms a body read waits for its bytes), `limits`, `env`
  (merged over a request step's), `answer` (a function of a host call's
  operation and argument, which answers its JSON or `:cancel`).
  Answers the decoded reply, or the outcome of a call that gave none, and
  whether it ran in a kept instance.
  """
  @spec run(t(), String.t(), keyword()) :: {term(), boolean()}
  def run(host, source, opts \\ []) do
    body = Keyword.get(opts, :body, "")
    env = Map.merge(@env, Map.new(Keyword.get(opts, :env, %{})))
    env = put_in(env, [:req, :body_size], byte_size(body))
    {:ok, frame} = Frame.request(source, env)

    limits = Map.merge(@limits, Map.new(Keyword.get(opts, :limits, %{})))

    limits =
      case Keyword.fetch(opts, :label) do
        {:ok, label} ->
          Map.put(limits, :keep_as, :crypto.hash(:sha256, :erlang.term_to_binary(label)))

        :error ->
          limits
      end

    free = Map.get(limits, :free, 0xFFFF_FFFF_FFFF_FFFF)
    call = Protocol.call(host.module.raw, "alternera_run", frame, limits, free)
    :ok = send_frame(host.port, call)
    body = {body, Keyword.get(opts, :body_after, 0)}
    serve(host.port, body, Keyword.get(opts, :answer, fn _op, _arg -> "[]" end))
  end

  defp send_frame(port, frame),
    do: Protocol.send_frame(port, frame, System.monotonic_time(:millisecond) + 5_000)

  defp serve(port, body, answer) do
    receive do
      {^port, {:data, frame}} ->
        case Protocol.decode(frame) do
          {:result, :ok, reused?, _memory, reply} ->
            {Frame.decode_reply(reply), reused?}

          {:result, outcome, reused?, _memory, _text} ->
            {outcome, reused?}

          {:body_read, _which, offset, len} ->
            {bytes, after_ms} = body
            Process.sleep(after_ms)
            from = min(offset, byte_size(bytes))
            piece = binary_part(bytes, from, min(len, byte_size(bytes) - from))
            send_frame(port, Protocol.body(piece))
            serve(port, body, answer)

          {:grow, _want} ->
            send_frame(port, Protocol.grow(true))
            serve(port, body, answer)

          {:host_call, op, arg} ->
            case answer.(op, arg) do
              :cancel -> send_frame(port, Protocol.cancel())
              json -> send_frame(port, Protocol.host_reply([0, json]))
            end

            serve(port, body, answer)
        end

      {^port, {:exit_status, status}} ->
        raise "the host process exited with status #{status}"
    after
      15_000 -> raise "the host process did not answer"
    end
  end
end
