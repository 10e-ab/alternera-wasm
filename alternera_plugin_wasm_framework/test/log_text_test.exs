defmodule Alternera.PluginWasmFramework.LogTextTest do
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.LogText

  test "control characters are escaped, so the text stays on one line" do
    assert LogText.one_line("a\nb\rc\td\x00e\x7f") == ~S(a\nb\rc\td\x00e\x7F)
  end

  test "the Unicode line breaks are escaped too" do
    assert LogText.one_line("a\u0085b\u2028c\u2029d") == ~S(a\u0085b\u2028c\u2029d)
    # Other text outside ASCII stays as it is.
    assert LogText.one_line("café ✓") == "café ✓"
  end

  test "line/1 cuts to 1,024 bytes" do
    assert LogText.line(String.duplicate("a", 2000)) == String.duplicate("a", 1024) <> "…"
  end

  test "text over the limit is cut on a character boundary and marked" do
    assert LogText.cut("short", 10) == "short"
    assert LogText.cut("abcdef", 3) == "abc…"
    # "é" is two bytes: a cut through it drops the half character.
    assert LogText.cut("aé", 2) == "a…"
  end

  test "line/2 cuts before it escapes" do
    assert LogText.line("ab\ncd", 3) == ~S(ab\n…)
  end
end
