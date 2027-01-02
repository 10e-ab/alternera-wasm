defmodule Alternera.PluginWasmFramework.StreamScript do
  @moduledoc """
  A language step's Stream mode as its settings say it: the rules a Stream
  script keeps, and what the step reads of it before the body arrives. The
  rules and their words are Script's, so a script moves between the two.

  A Stream script defines `each(item)`, called for every element of an
  array of the body as it arrives (`PluginWasmFramework.RecordFilter`), and
  says where the array is with one line,
  `stream { from = "$.rows", as = "lines" }`, in the language's own syntax:
  `from` a path of object keys, the body itself when absent or `$`; `as`
  the name the array is sent under, `"$"` to send it alone; `omit_nulls`
  and `omit_empty` what is left out of what the script returns
  (`Alternera.Plugin.JsonOmit`). With an array inside the body it may also
  define `head(h)` and `tail(t, stats, h)`, for the keys around it.

  The framework parses no language, so the language hands it a **reader**
  (`%Language{stream: &Mod.read/1}`), which finds these things in a source
  without running it. A language without one has no Stream mode.
  """

  alias Alternera.Plugin.JsonOmit
  alias Alternera.Plugin.JsonPathSeek

  @typedoc """
  What a reader finds in a source: the top-level `functions` among `each`,
  `head` and `tail` with their number of parameters, the `line` (its
  values nil where not given) or nil without one, whether the script
  names a pipeline call (`pipeline?`), and the sides whose whole body it
  reads (`bodies`).
  """
  @type found :: %{
          functions: %{String.t() => non_neg_integer()},
          line:
            nil
            | %{
                from: String.t() | nil,
                as: String.t() | nil,
                omit_nulls: String.t() | nil,
                omit_empty: boolean() | nil
              },
          pipeline?: boolean(),
          bodies: [:request | :response]
        }

  @typedoc "A language's reader: what it found, or why the `stream` line cannot be read."
  @type reader :: (String.t() -> {:ok, found()} | {:error, String.t()})

  @typedoc """
  A prepared Stream script: the array's `path` (`[]` for the body
  itself), the name it is sent under (`as`: nil for its own, `:root` for
  the array alone), what is left out (`omit`), which of `head` and `tail`
  it defines (`hooks`), and whether the keys before the array are wanted
  (`keep_head?`), by `head` or by a `tail` of three parameters.
  """
  @type t :: %{
          path: [String.t()],
          as: nil | String.t() | :root,
          omit: JsonOmit.t(),
          hooks: [String.t()],
          keep_head?: boolean()
        }

  @doc """
  The mode of a step with this source: the one set, else the source's own,
  `stream` when it defines `each`. A language without a reader has only
  Full body.
  """
  @spec mode(reader() | nil, String.t() | nil, String.t() | nil) :: :stream | :full_body
  def mode(nil, _set, _source), do: :full_body
  def mode(_reader, "stream", _source), do: :stream
  def mode(_reader, "full_body", _source), do: :full_body
  def mode(reader, _unset, source), do: if(each?(reader, source), do: :stream, else: :full_body)

  @doc "Whether the source defines `each`, a Stream script's function."
  @spec each?(reader(), String.t() | nil) :: boolean()
  def each?(reader, source) when is_binary(source) do
    # Most scripts name it nowhere, and every step of a tenant is asked.
    String.contains?(source, "each") and
      case reader.(source) do
        {:ok, %{functions: functions}} -> Map.has_key?(functions, "each")
        # Its stream line cannot be read: a Stream script with a mistake in it.
        {:error, _message} -> true
      end
  end

  def each?(_reader, _source), do: false

  @doc """
  A Full body script, which may not be a Stream script: `:ok`, or why the
  save is refused.
  """
  @spec full_body(reader() | nil, String.t()) :: :ok | {:error, String.t()}
  def full_body(nil, _source), do: :ok

  def full_body(reader, source) do
    case if(String.contains?(source, ["each", "stream"]), do: reader.(source), else: :none) do
      {:ok, %{functions: %{"each" => _arity}}} ->
        {:error,
         "the script is in Full body mode but defines each, a Stream script's function: switch to Stream, or remove each"}

      {:ok, %{line: %{}}} ->
        {:error,
         "the script declares stream but defines no function each: define each(item), called for every element of the array, and switch to Stream"}

      {:error, message} ->
        {:error, message}

      _other ->
        :ok
    end
  end

  @doc """
  A Stream script of the step's `side`, prepared, or why it cannot be one.
  """
  @spec read(reader(), String.t(), :request | :response) :: {:ok, t()} | {:error, String.t()}
  def read(reader, source, side) do
    with {:ok, found} <- reader.(source),
         :ok <- each(found),
         :ok <- own_body(found, side),
         {:ok, path, as, omit} <- line(found.line),
         {:ok, hooks} <- hooks(found.functions, path, as) do
      {:ok,
       %{
         path: path,
         as: as,
         omit: omit,
         hooks: hooks,
         keep_head?:
           "head" in hooks or ("tail" in hooks and Map.fetch!(found.functions, "tail") >= 3)
       }}
    end
  end

  defp each(%{functions: functions, pipeline?: pipeline?}) do
    cond do
      not Map.has_key?(functions, "each") ->
        {:error,
         "the script is in Stream mode but defines no function each: define each(item), called per element of the array, or switch to Full body"}

      pipeline? ->
        {:error,
         "the script is in Stream mode and names pipeline.call: a Stream script cannot call a pipeline for every element"}

      true ->
        :ok
    end
  end

  defp own_body(%{bodies: bodies}, side) do
    base = if side == :response, do: "res", else: "req"

    if side in bodies,
      do:
        {:error,
         "the script is in Stream mode but reads #{base}.body, the whole body, which a stream never has: read the parts in head, each and tail, or switch to Full body"},
      else: :ok
  end

  defp line(nil), do: {:ok, [], nil, JsonOmit.none()}

  defp line(line) do
    with {:ok, path} <- from(line.from),
         {:ok, as} <- as(line.as, path),
         {:ok, omit} <- omit(line),
         do: {:ok, path, as, omit}
  end

  defp from(nil), do: {:ok, []}

  defp from(from) do
    with {:error, message} <- JsonPathSeek.keys(from), do: {:error, "stream's from " <> message}
  end

  defp as(nil, _path), do: {:ok, nil}
  defp as("$", _path), do: {:ok, :root}

  defp as(_name, []),
    do:
      {:error,
       "stream's as renames an array inside the body; the body itself has no name to change"}

  defp as(name, path), do: {:ok, if(name == List.last(path), do: nil, else: name)}

  defp omit(%{omit_nulls: nulls, omit_empty: empty}) do
    with {:error, message} <- JsonOmit.parse(nulls, empty), do: {:error, "stream's " <> message}
  end

  defp hooks(functions, path, as) do
    hooks = Enum.filter(["head", "tail"], &Map.has_key?(functions, &1))

    cond do
      hooks == [] ->
        {:ok, []}

      path == [] ->
        {:error,
         "the script defines #{Enum.join(hooks, " and ")} for the keys around an array inside the body, but streams the body itself: name the array with stream { from = \"$.rows\" }"}

      as == :root and "tail" in hooks ->
        {:error,
         "the script sends the array alone (stream's as = \"$\"), so tail has nowhere to put its keys: remove tail"}

      true ->
        {:ok, hooks}
    end
  end
end
