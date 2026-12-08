defmodule Alternera.PluginWasmFramework.Frame do
  @moduledoc """
  The frames of guest interface version 0 (`c_src/alternera_guest.h`), the
  host's side. A field is a 32-bit little-endian length and that many
  bytes.

    * The **request frame** `alternera_run` gets: the source as a field,
      then the env, a JSON object, to the end (`request/2`). Bodies are not
      in it: the guest reads them through `alternera.body_read`.
    * The **reply frame** it answers: a status byte, a flags byte and four
      fields, `a`, `b`, `c` and `outputs` (`decode_reply/1`), whose
      meaning depends on the status.
    * A **host call's answer**: `0` and the operation's JSON answer, or `1`
      and two fields, the error's type and its message
      (the runtime writes it from what the host function gave).
    * What **`alternera_check`** answers: a JSON array of `{"line",
      "message"}` (`decode_check/1`).

  JSON objects in a returned value or in `outputs` are decoded as
  `Jason.OrderedObject`, keeping the order the script built them in, as
  Script's ordered JSON does.
  """

  @returned 0
  @nothing 1
  @failed 2
  @script_error 3
  @allocation_refused 4
  @invalid_result 5
  @host_error 6

  @value_json 1
  @has_content_type 2

  # A host call's operation name and argument, at most: both runtimes
  # refuse a larger one in the guest, before a byte of it reaches the
  # node (the Rust host keeps the same numbers, `MAX_HOST_OP_BYTES`,
  # `MAX_HOST_ARG_BYTES`). 8 MiB holds a store value at the store's
  # default limit (1 MiB) many times over, escaped as JSON.
  @max_host_op_bytes 64
  @max_host_arg_bytes 8 * 1_048_576

  @doc "The most bytes a host call's operation name may have."
  @spec max_host_op_bytes() :: pos_integer()
  def max_host_op_bytes, do: @max_host_op_bytes

  @doc "The most bytes a host call's argument may have."
  @spec max_host_arg_bytes() :: pos_integer()
  def max_host_arg_bytes, do: @max_host_arg_bytes

  @doc """
  Whether a host call of an `op_len`-byte operation and an `arg_len`-byte
  argument is within the caps; when not, the error the guest gets.
  """
  @spec host_call_within_caps(integer(), integer()) :: :ok | {:error, String.t(), String.t()}
  def host_call_within_caps(op_len, arg_len) do
    cond do
      op_len > @max_host_op_bytes ->
        {:error, "argument_too_large",
         "a host operation's name is at most #{@max_host_op_bytes} bytes, got #{op_len}"}

      arg_len > @max_host_arg_bytes ->
        {:error, "argument_too_large",
         "a host call's argument is at most #{@max_host_arg_bytes} bytes, got #{arg_len}"}

      true ->
        :ok
    end
  end

  @doc "A host call's answer as the guest reads it (`alternera_host`)."
  @spec host_answer({:ok, iodata()} | {:error, String.t(), String.t()}) :: iodata()
  def host_answer({:ok, answer}), do: [0 | answer]
  def host_answer({:error, type, message}), do: [1, field(type), field(message)]

  defp field(text) do
    text = IO.iodata_to_binary(text)
    [<<byte_size(text)::little-32>>, text]
  end

  @typedoc "A returned value: the raw bytes of a string, or a JSON value."
  @type value :: {:raw, binary()} | {:json, term()}

  @typedoc "The named values a script set in `outputs`: name to JSON value."
  @type outputs :: %{String.t() => term()}

  @type reply ::
          {:returned, value(), String.t() | nil, outputs()}
          | {:nothing, outputs()}
          | {:failed, String.t(), String.t(), integer() | {:invalid, String.t()} | nil, outputs()}
          | {:script_error, String.t(), pos_integer() | nil, outputs()}
          | :allocation_refused
          | {:invalid_result, String.t(), outputs()}
          | {:host_error, String.t(), String.t(), outputs()}

  @doc "The request frame for `source` and `env` (a map JSON can encode)."
  @spec request(String.t(), map()) :: {:ok, iodata()} | {:error, String.t()}
  def request(source, env) when is_binary(source) and is_map(env) do
    case Jason.encode_to_iodata(env) do
      {:ok, json} ->
        {:ok, [<<byte_size(source)::little-32>>, source, json]}

      {:error, error} ->
        {:error, "the exchange holds what JSON cannot: #{Exception.message(error)}"}
    end
  end

  @doc "A reply frame read back, or `{:error, why}` for one that is not well formed."
  @spec decode_reply(binary()) :: reply() | {:error, String.t()}
  def decode_reply(<<@allocation_refused, _rest::binary>>), do: :allocation_refused

  def decode_reply(<<status, flags, rest::binary>>) do
    with {:ok, [a, b, c, outputs]} <- fields(rest, 4, []),
         {:ok, outputs} <- outputs(outputs) do
      reply(status, flags, a, b, c, outputs)
    end
  end

  def decode_reply(_reply), do: {:error, "the guest's reply is not a reply frame"}

  defp reply(@returned, flags, a, b, _c, outputs) do
    type = if Bitwise.band(flags, @has_content_type) != 0, do: b

    if Bitwise.band(flags, @value_json) != 0 do
      case decode_json(a) do
        {:ok, value} -> {:returned, {:json, value}, type, outputs}
        {:error, why} -> {:error, "the returned value is not JSON: #{why}"}
      end
    else
      {:returned, {:raw, a}, type, outputs}
    end
  end

  defp reply(@nothing, _flags, _a, _b, _c, outputs), do: {:nothing, outputs}

  defp reply(@failed, _flags, type, message, status, outputs),
    do: {:failed, type, message, status(status), outputs}

  defp reply(@script_error, _flags, message, line, _c, outputs),
    do: {:script_error, message, number(line), outputs}

  defp reply(@invalid_result, _flags, message, _b, _c, outputs),
    do: {:invalid_result, message, outputs}

  defp reply(@host_error, _flags, type, message, _c, outputs),
    do: {:host_error, type, message, outputs}

  defp reply(status, _flags, _a, _b, _c, _outputs),
    do: {:error, "the guest answered an unknown status #{status}"}

  defp fields(rest, 0, acc), do: if(rest == <<>>, do: {:ok, Enum.reverse(acc)}, else: trailing())

  defp fields(<<len::little-32, field::binary-size(len), rest::binary>>, n, acc),
    do: fields(rest, n - 1, [field | acc])

  defp fields(_rest, _n, _acc), do: {:error, "the guest's reply frame is cut short"}

  defp trailing, do: {:error, "the guest's reply frame has bytes after its fields"}

  defp outputs(<<>>), do: {:ok, %{}}

  defp outputs(json) do
    case decode_json(json) do
      {:ok, %Jason.OrderedObject{values: values}} -> {:ok, Map.new(values)}
      {:ok, _other} -> {:error, "outputs must be an object of names to values"}
      {:error, why} -> {:error, "outputs is not JSON: #{why}"}
    end
  end

  # A `fail`'s status as the script gave it: nil for none, the number, or
  # `{:invalid, text}` for anything else (the step refuses it).
  defp status(<<>>), do: nil

  defp status(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _other -> {:invalid, text}
    end
  end

  defp number(<<>>), do: nil

  defp number(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> n
      _other -> nil
    end
  end

  @doc """
  What `alternera_check` answered: `:ok`, or the problems as `{line,
  message}` (`line` nil when the guest named none).
  """
  @spec decode_check(binary()) :: :ok | {:error, [{pos_integer() | nil, String.t()}]}
  def decode_check(json) do
    case Jason.decode(json) do
      {:ok, []} ->
        :ok

      {:ok, problems} when is_list(problems) ->
        {:error,
         Enum.map(problems, fn
           %{"line" => line, "message" => message} when is_integer(line) -> {line, "#{message}"}
           %{"message" => message} -> {nil, "#{message}"}
           other -> {nil, inspect(other)}
         end)}

      _other ->
        {:error, [{nil, "the language module's check answered no list of problems"}]}
    end
  end

  @doc "`text` as JSON, objects in their order."
  @spec decode_json(binary()) :: {:ok, term()} | {:error, String.t()}
  def decode_json(text) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, value} -> {:ok, value}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end
end
