defmodule Alternera.PluginWasmFramework.StreamReader do
  @moduledoc """
  A Stream script's reader for the test guest, whose scripts are commands:
  `each FROM HOOK …` (and `eachspin`, `eachtrap`) streams the array at FROM
  with the hooks named, `head`, `tail` or `tail3`.
  """

  def read(source) do
    case String.split(source) do
      ["each" <> _how | rest] ->
        {from, hooks} = List.pop_at(rest, 0)
        line = from && %{from: from, as: nil, omit_nulls: nil, omit_empty: nil}
        {:ok, %{functions: functions(hooks), line: line, pipeline?: false, bodies: []}}

      _other ->
        {:ok, %{functions: %{}, line: nil, pipeline?: false, bodies: []}}
    end
  end

  defp functions(hooks) do
    Map.new([{"each", 1} | Enum.map(hooks, &hook/1)])
  end

  defp hook("head"), do: {"head", 1}
  defp hook("tail"), do: {"tail", 2}
  defp hook("tail3"), do: {"tail", 3}
end
