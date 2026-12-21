defmodule Alternera.PluginWasmFramework.LogText do
  @moduledoc """
  Text a guest chose, made fit for one line of the node's log: cut to a
  byte limit on a character boundary, and every control character
  escaped, so a guest can neither forge a log line of its own nor write
  megabytes into one. `HostCalls` uses it for the `log` host call and
  `Language` for the failures it reports.
  """

  @doc """
  Cuts `text` to `max` bytes (1,024 unless given) and escapes its control
  characters.
  """
  @spec line(String.t(), pos_integer()) :: String.t()
  def line(text, max \\ 1024), do: text |> cut(max) |> one_line()

  @doc """
  Escapes control characters: a line break or any other byte below 0x20,
  DEL, and the Unicode line breaks NEL, LINE SEPARATOR and PARAGRAPH
  SEPARATOR (U+0085, U+2028, U+2029), which some log viewers break a line
  on, so the text stays on one line.
  """
  @spec one_line(String.t()) :: String.t()
  def one_line(text) do
    text
    |> String.replace(~r/[\x00-\x1f\x7f]/, &escape_control/1)
    |> String.replace(["\u0085", "\u2028", "\u2029"], &escape_separator/1)
  end

  defp escape_control("\n"), do: "\\n"
  defp escape_control("\r"), do: "\\r"
  defp escape_control("\t"), do: "\\t"
  defp escape_control(<<byte>>), do: "\\x" <> Base.encode16(<<byte>>)

  defp escape_separator("\u0085"), do: "\\u0085"
  defp escape_separator("\u2028"), do: "\\u2028"
  defp escape_separator("\u2029"), do: "\\u2029"

  @doc """
  Cuts `text` to at most `max` bytes, ending it with "…" when it was cut.
  """
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, max) when byte_size(text) <= max, do: text

  def cut(text, max) do
    # On a character boundary: a cut through a UTF-8 sequence would leave
    # bytes the log cannot show.
    text
    |> binary_part(0, max)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
    |> Kernel.<>("…")
  end
end
