defmodule Alternera.Plugins.Lua54.Source do
  @moduledoc """
  What a Stream step reads of its script before the body arrives
  (`PluginWasmFramework.StreamScript`'s reader), without running it: the
  top-level functions `each`, `head` and `tail`, the `stream { … }` line,
  and the sides whose whole body it names.

  A scan of the script's tokens that follows blocks and brackets, so
  nothing in a comment, a string or another function is taken for one of
  them. It is no parser: whether the script is Lua at all is the module's
  own check when the step is saved (`alternera_check`).
  """

  alias Alternera.PluginWasmFramework.StreamScript

  @functions ~w(each head tail)
  @strings ~w(from as omit_nulls)
  @opens ~w(function do if repeat)
  @closes ~w(end until)
  @base %{"req" => :request, "res" => :response}
  # A name after one of these is no statement's first word.
  @inside [".", ":", "=", "," | ~w(local function return goto and or not)]

  @not_at_top "stream must stand at the top level of the script, outside functions and blocks"

  @spec read(String.t()) :: {:ok, StreamScript.found()} | {:error, String.t()}
  def read(source) do
    found = %{functions: %{}, line: nil, pipeline?: false, bodies: []}

    with {:ok, found} <- scan(tokens(source, []), nil, 0, found),
         do:
           {:ok, found |> Map.drop([:own_stream?, :bound?]) |> Map.update!(:bodies, &Enum.uniq/1)}
  end

  ## The statements looked for

  defp scan([], _before, _depth, found), do: {:ok, found}

  defp scan([{:name, "function"}, {:name, name}, "(" | rest], before, 0, found)
       when name in @functions and before != "local",
       do: scan(rest, "(", 2, defined(found, name, rest))

  defp scan([{:name, name}, "=", {:name, "function"}, "(" | rest], before, 0, found)
       when name in @functions and before not in @inside,
       do: scan(rest, "(", 2, defined(found, name, rest))

  # A top-level `stream` of the script's own: none of its calls is the line.
  # A function's own block has begun where its name stands.
  defp scan([{:name, "stream"}, next | rest], before, depth, found)
       when (before == "function" and depth == 1) or (before == "local" and depth == 0) or
              (next == "=" and before not in @inside and depth == 0),
       do: scan([next | rest], "stream", depth, Map.merge(found, %{own_stream?: true, line: nil}))

  # One bound inside a block (a local, a parameter, a loop's variable): the
  # calls in blocks may be of it, so none of them is refused as the line.
  defp scan([{:name, "stream"}, next | rest], before, depth, found)
       when before in ["local", "for", "(", ","] and
              next in [",", ")", "=", "<", {:name, "in"}] and not is_map_key(found, :bound?),
       do: scan([{:name, "stream"}, next | rest], before, depth, Map.put(found, :bound?, true))

  defp scan([{:name, "stream"}, next | rest], _before, depth, %{own_stream?: true} = found),
    do: scan([next | rest], "stream", depth, found)

  # The line is read whether its block runs or not, so it may stand in none.
  defp scan([{:name, "stream"}, "{" | _rest], before, depth, found)
       when depth > 0 and before not in @inside and not is_map_key(found, :bound?),
       do: {:error, @not_at_top}

  defp scan([{:name, "stream"}, "(", "{" | _rest], before, depth, found)
       when depth > 0 and before not in @inside and not is_map_key(found, :bound?),
       do: {:error, @not_at_top}

  defp scan([{:name, "stream"}, next | rest], before, 0, found)
       when before not in @inside and (next in ["(", "{"] or is_tuple(next)) do
    cond do
      # A name on its own before the next statement.
      match?({:name, _word}, next) ->
        scan([next | rest], "stream", 0, found)

      found.line != nil ->
        {:error, "stream is declared more than once"}

      true ->
        with {:ok, line} <- arguments([next | rest]),
             do: scan([next | rest], "stream", 0, %{found | line: line})
    end
  end

  defp scan([{:name, base}, ".", {:name, "body"} | rest], before, depth, found)
       when is_map_key(@base, base) and before not in [".", ":"],
       do: scan(rest, "body", depth, body(found, base))

  defp scan([{:name, base}, "[", {:string, "body"}, "]" | rest], before, depth, found)
       when is_map_key(@base, base) and before not in [".", ":"],
       do: scan(rest, "]", depth, body(found, base))

  defp scan([{:name, "pipeline"}, next | rest], before, depth, found)
       when before not in [".", ":"] and next in [".", "["],
       do:
         scan(rest, next, if(next == "[", do: depth + 1, else: depth), %{found | pipeline?: true})

  defp scan([{:name, word} | rest], before, depth, found) do
    depth =
      cond do
        before in [".", ":"] -> depth
        word in @opens -> depth + 1
        word in @closes -> depth - 1
        true -> depth
      end

    scan(rest, word, depth, found)
  end

  defp scan([{:string, _value} | rest], _before, depth, found),
    do: scan(rest, "string", depth, found)

  defp scan([symbol | rest], _before, depth, found) when symbol in ["(", "{", "["],
    do: scan(rest, symbol, depth + 1, found)

  defp scan([symbol | rest], _before, depth, found) when symbol in [")", "}", "]"],
    do: scan(rest, symbol, depth - 1, found)

  defp scan([symbol | rest], _before, depth, found), do: scan(rest, symbol, depth, found)

  defp defined(found, name, parameters),
    do: put_in(found.functions[name], arity(parameters, 0))

  defp arity([{:name, _parameter} | rest], count), do: arity(rest, count + 1)
  # Any number of them: `tail(...)` may read all three.
  defp arity(["..." | _rest], count), do: max(count, 3)
  defp arity(["," | rest], count), do: arity(rest, count)
  defp arity(_rest, count), do: count

  defp body(found, base), do: %{found | bodies: [Map.fetch!(@base, base) | found.bodies]}

  ## The stream line

  defp arguments(["(", "{" | rest]), do: fields(rest, no_fields())
  defp arguments(["{" | rest]), do: fields(rest, no_fields())

  defp arguments(_other),
    do: {:error, "stream takes one table: stream { from = \"$.rows\", as = \"lines\" }"}

  defp no_fields, do: %{from: nil, as: nil, omit_nulls: nil, omit_empty: nil}

  defp fields(["}" | _rest], line), do: {:ok, line}

  defp fields([{:name, key}, "=", {:string, value}, next | rest], line)
       when key in @strings and is_binary(value) and next in [",", ";", "}"],
       do: next_field(next, rest, Map.put(line, String.to_existing_atom(key), value))

  defp fields([{:name, "omit_empty"}, "=", {:name, boolean}, next | rest], line)
       when boolean in ["true", "false"] and next in [",", ";", "}"],
       do: next_field(next, rest, %{line | omit_empty: boolean == "true"})

  defp fields([{:name, key}, "=" | _rest], _line) when key in @strings,
    do: {:error, "stream's #{key} must be a literal string, read before the body arrives"}

  defp fields([{:name, "omit_empty"}, "=" | _rest], _line),
    do: {:error, "stream's omit_empty must be true or false, read before the body arrives"}

  defp fields([{:name, key}, "=" | _rest], _line),
    do: {:error, "stream takes from, as, omit_nulls and omit_empty, not #{key}"}

  defp fields(_other, _line),
    do: {:error, "stream takes named fields: stream { from = \"$.rows\", as = \"lines\" }"}

  defp next_field("}", _rest, line), do: {:ok, line}
  defp next_field(_separator, rest, line), do: fields(rest, line)

  ## Tokens: names, strings (nil for one with an escape not read here) and
  ## symbols, a number as "0": nothing looked for holds one.

  defp tokens(<<>>, acc), do: Enum.reverse(acc)

  defp tokens("--[" <> rest, acc) do
    case long_level(rest, 0) do
      {:ok, level, rest} -> rest |> long(level) |> elem(1) |> tokens(acc)
      :none -> tokens(line_end(rest), acc)
    end
  end

  defp tokens("--" <> rest, acc), do: tokens(line_end(rest), acc)

  defp tokens("[" <> rest, acc) do
    case long_level(rest, 0) do
      {:ok, level, rest} ->
        {value, rest} = long(rest, level)
        tokens(rest, [{:string, value} | acc])

      :none ->
        tokens(rest, ["[" | acc])
    end
  end

  defp tokens(<<quote, rest::binary>>, acc) when quote in [?", ?'] do
    {value, rest} = quoted(rest, quote, [])
    tokens(rest, [{:string, value} | acc])
  end

  defp tokens("..." <> rest, acc), do: tokens(rest, ["..." | acc])

  for symbol <- ~w(.. :: == ~= <= >=) do
    defp tokens(unquote(symbol) <> rest, acc), do: tokens(rest, [unquote(symbol) | acc])
  end

  defp tokens(<<c, _::binary>> = text, acc) when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {word, rest} = word(text)
    tokens(rest, [{:name, word} | acc])
  end

  defp tokens(<<c, _::binary>> = text, acc) when c in ?0..?9,
    do: text |> word() |> elem(1) |> tokens(["0" | acc])

  defp tokens(<<c, rest::binary>>, acc) when c in ~c" \t\r\n\v\f" or c > 127,
    do: tokens(rest, acc)

  defp tokens(<<c, rest::binary>>, acc), do: tokens(rest, [<<c>> | acc])

  defp word(text) do
    size = word_size(text, 0)
    <<word::binary-size(^size), rest::binary>> = text
    {word, rest}
  end

  defp word_size(text, size) do
    case text do
      <<_::binary-size(^size), c, _::binary>>
      when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ ->
        word_size(text, size + 1)

      _end ->
        size
    end
  end

  defp line_end(text) do
    case :binary.split(text, "\n") do
      [_comment, rest] -> rest
      [_comment] -> ""
    end
  end

  # `[[`, `[==[`: after the first bracket.
  defp long_level("[" <> rest, level), do: {:ok, level, rest}
  defp long_level("=" <> rest, level), do: long_level(rest, level + 1)
  defp long_level(_other, _level), do: :none

  defp long(text, level) do
    case :binary.split(text, "]" <> String.duplicate("=", level) <> "]") do
      [value, rest] -> {value, rest}
      [_unfinished] -> {nil, ""}
    end
  end

  @escapes %{?n => ?\n, ?t => ?\t, ?r => ?\r, ?\\ => ?\\, ?" => ?", ?' => ?'}

  defp quoted(<<quote, rest::binary>>, quote, acc),
    do: {acc && acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp quoted(<<?\\, c, rest::binary>>, quote, acc) when acc != nil and is_map_key(@escapes, c),
    do: quoted(rest, quote, [Map.fetch!(@escapes, c) | acc])

  defp quoted(<<?\\, _c, rest::binary>>, quote, _acc), do: quoted(rest, quote, nil)
  defp quoted(<<c, rest::binary>>, quote, acc), do: quoted(rest, quote, acc && [c | acc])
  defp quoted(<<>>, _quote, _acc), do: {nil, ""}
end
