defmodule Alternera.Plugins.Lua54.SourceTest do
  @moduledoc "What a Stream step finds in a script without running it."
  use ExUnit.Case, async: true

  alias Alternera.Plugins.Lua54.Source

  defp found(source) do
    assert {:ok, found} = Source.read(source)
    found
  end

  defp functions(source), do: found(source).functions

  test "the top-level functions, with their parameters" do
    assert functions("""
           function head(h) return h end
           each = function(item, ...) return item end
           function tail(t, stats, h)
             if t then for i = 1, 2 do local x = function() end end end
             repeat x = 1 until x
             while true do break end
             return t
           end
           """) == %{"head" => 1, "each" => 3, "tail" => 3}

    assert functions("function each() end") == %{"each" => 0}
  end

  test "nothing in a comment, a string, a table or another function" do
    for source <- [
          "-- function each(item) end",
          "--[[\nfunction each(item) end\n]]",
          "--[==[ ]] function each(item) end ]==]",
          ~S|local s = "function each(item) end"|,
          ~S|local s = 'it\'s function each(item) end'|,
          "local s = [[ function each(item) end ]]",
          "local s = [==[ ]] function each(item) end ]==]",
          "local function each(item) end",
          "local each = function(item) end",
          "function m.each(item) end",
          "function m:each(item) end",
          "m.each = function(item) end",
          "m = { each = function(item) end }",
          "function other() each = function(item) end end",
          "if x then function each(item) end end",
          "do function each(item) end end",
          "local a, each = 1, function() end",
          "list.each(function(item) end)"
        ] do
      assert functions(source) == %{}, source
    end
  end

  test "a function of any number of parameters may read all of them" do
    assert functions("function tail(...) end function each(...) end") == %{
             "tail" => 3,
             "each" => 3
           }
  end

  test "a function after nested blocks is still top level" do
    source = """
    local t = { ["end"] = 1, f = function() if a then return 1 elseif b then return 2 else return 3 end end }
    t["end"] = t[1]
    for k, v in pairs(t) do while v do v = nil end end
    goto done
    ::done::
    function each(item) return item end
    """

    assert functions(source) == %{"each" => 1}
  end

  test "the stream line" do
    line = %{from: "$.rows", as: "lines", omit_nulls: "all", omit_empty: true}

    for source <- [
          ~S|stream { from = "$.rows", as = "lines", omit_nulls = "all", omit_empty = true }|,
          ~S|stream({ from = '$.rows'; as = [[lines]], omit_nulls = "all", omit_empty = true, })|,
          ~S|local x = 1 stream { from = "$.rows", as = "lines", omit_nulls = "all", omit_empty = true } each = nil|
        ] do
      assert found(source).line == line, source
    end

    assert found("stream {}").line == %{from: nil, as: nil, omit_nulls: nil, omit_empty: nil}
    assert found(~S|stream { from = "$[\"a\"]" }|).line.from == ~S|$["a"]|

    for source <- [
          "-- stream { from = 1 }",
          "local stream = { from = 1 }",
          "m.stream { from = 1 }",
          "local function stream(x) return x end stream(req.body)",
          "function stream(x) return x end stream { from = 1 }",
          "stream = f stream(1)",
          "for _, stream in ipairs(list) do stream({1}) end",
          "for stream = 1, 2 do stream {} end",
          "local function w(stream, x) stream({x}) end",
          "function w(x, stream) stream {} end",
          "do local stream = f stream({1}) end",
          "stream = nil"
        ] do
      assert found(source).line == nil, source
    end
  end

  test "a stream line that cannot be read before the body arrives says why" do
    for {source, message} <- [
          {"stream { from = path }",
           "stream's from must be a literal string, read before the body arrives"},
          {~S|stream { from = "$." .. name }|,
           "stream's from must be a literal string, read before the body arrives"},
          {~S|stream { from = "\x24" }|,
           "stream's from must be a literal string, read before the body arrives"},
          {"stream { omit_empty = 1 }",
           "stream's omit_empty must be true or false, read before the body arrives"},
          {"stream { path = 1 }", "stream takes from, as, omit_nulls and omit_empty, not path"},
          {~S|stream { "$.rows" }|,
           ~S(stream takes named fields: stream { from = "$.rows", as = "lines" })},
          {~S|stream "$.rows"|,
           ~S(stream takes one table: stream { from = "$.rows", as = "lines" })},
          {"stream(options)",
           ~S(stream takes one table: stream { from = "$.rows", as = "lines" })},
          {"do stream { from = '$.rows' } end",
           "stream must stand at the top level of the script, outside functions and blocks"},
          {"function f() stream({}) end",
           "stream must stand at the top level of the script, outside functions and blocks"},
          {"stream {} stream {}", "stream is declared more than once"}
        ] do
      assert Source.read(source) == {:error, message}, source
    end
  end

  test "the whole bodies and the pipeline calls it names" do
    assert found("function each(i) return req.body end").bodies == [:request]
    assert found(~S|x = res["body"] y = res.body|).bodies == [:response]
    assert found(~S|x = i.req.body y = req.headers.body -- req.body|).bodies == []
    assert found(~S|pipeline.call("x")|).pipeline?
    refute found(~S|log("pipeline.call") x = i.pipeline|).pipeline?
  end

  test "a script that is no Lua is read as far as it goes" do
    for source <- [
          "",
          "function",
          "function each(",
          "stream",
          "\"",
          "--[[",
          "[==[",
          "end end }",
          "é ∑"
        ],
        do: assert({:ok, _found} = Source.read(source))

    assert {:error, _why} = Source.read("stream {")
  end
end
