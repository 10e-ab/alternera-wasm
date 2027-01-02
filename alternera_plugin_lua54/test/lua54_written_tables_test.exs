defmodule Alternera.Plugins.Lua54WrittenTablesTest do
  @moduledoc """
  A table written `{ name = value, … }` keeps its names in written order,
  and JSON gets null for one without a value, as in the Script step. The
  names sit in Lua's own table (`guest/lua-written-names.patch`), where a
  script sees nothing of them.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Lua54

  @got %{"in" => "vars", "name" => "got"}

  defp run(source, settings \\ %{}, context \\ %{}) do
    settings = Map.merge(%{"direction" => "request", "source" => source}, settings)

    context =
      Map.merge(
        %{
          phase: :request_body,
          side: :request,
          tenant_id: "written-#{System.unique_integer([:positive])}",
          tenant_vars: %{}
        },
        context
      )

    Lua54
    |> PluginTest.step!(settings)
    |> PluginTest.run_step(:request_body, "body", PluginTest.context(context))
  end

  defp text(source, settings \\ %{}) do
    assert {:ok, _body, _summary, %{writes: writes}} = run(source, settings)
    Enum.find_value(writes, fn {target, value} -> target.in == :request_body && value end)
  end

  defp error(source) do
    assert {:error, :script_error, message} = run(source)
    message
  end

  defp encoded(table), do: text("return json.encode(#{table})")

  # `names` as the fields of a constructor and as the JSON they give.
  defp fields(names, lua, json) do
    numbered = Enum.with_index(names, 1)

    {"{ " <> Enum.map_join(numbered, ", ", lua) <> " }",
     "{" <> (numbered |> Enum.map(json) |> Enum.reject(&is_nil/1) |> Enum.join(",")) <> "}"}
  end

  describe "written order" do
    test "is kept, nested and with quoted names" do
      assert encoded(~s|{ z = 1, ["b-c"] = { y = 1, x = { 1, 2 } }, a = true, [ [[q]] ] = 0; }|) ==
               ~s({"z":1,"b-c":{"y":1,"x":[1,2]},"a":true,"q":0})
    end

    test "is kept for any number of names, with and without values and left out" do
      :rand.seed(:exsss, {4, 5, 6})

      for count <- [1, 2, 3, 5, 8, 31, 32, 33, 34, 64, 65, 300] do
        names = 1..count |> Enum.map(&"k#{&1}") |> Enum.shuffle()

        {lua, json} =
          fields(names, fn {n, v} -> "#{n} = #{v}" end, fn {n, v} -> ~s("#{n}":#{v}) end)

        assert encoded(lua) == json

        {lua, json} =
          fields(
            names,
            fn
              {n, v} when rem(v, 3) == 0 -> "#{n} = nil"
              {n, v} when rem(v, 3) == 1 -> "#{n} = omit_blank('')"
              {n, v} -> "#{n} = #{v}"
            end,
            fn
              {n, v} when rem(v, 3) == 0 -> ~s("#{n}":null)
              {_n, v} when rem(v, 3) == 1 -> nil
              {n, v} -> ~s("#{n}":#{v})
            end
          )

        assert encoded(lua) == json
      end
    end

    test "is kept past 255 constants in a function, and for long names" do
      long = String.duplicate("long", 30)
      strings = Enum.map_join(1..400, ", ", &~s("c#{&1}"))

      assert text("""
             local many = { #{strings} }
             return json.encode({ zz1 = many[400], #{long} = nil, aa1 = omit_blank(nil), ["#{long}2"] = 1, b1 = 2 })
             """) == ~s({"zz1":"c400","#{long}":null,"#{long}2":1,"b1":2})
    end

    test "is followed by the keys a script adds; a removed key is gone" do
      assert text("""
             local o = { b = 1, a = 2, password = "p" }
             o.z = 3
             o.c = 4
             o.password = nil
             return json.encode(o)
             """) == ~s({"b":1,"a":2,"c":4,"z":3})

      assert text("""
             local o = { b = 1, a = 2 }
             for k in pairs(o) do o[k] = nil end
             return json.encode(o)
             """) == "{}"
    end

    test "an emptied table filled with a list is a list" do
      assert text("""
             local o = { n = 1 }
             o.n = nil
             o[1] = "x"
             o[2] = "y"
             return json.encode(o)
             """) == ~s(["x","y"])
    end

    test "survives setmetatable, which works as on any table" do
      assert text("""
             local o = setmetatable({ z = 1, n = nil, a = 2 }, { __index = { q = 3 } })
             return json.encode(o) .. o.q
             """) == ~s({"z":1,"n":null,"a":2}3)

      assert text("""
             local class = { __index = { q = 3 }, __call = function() return "called" end }
             local o = setmetatable({ x = 1 }, class)
             return o.q .. o() .. tostring(getmetatable(o) == class)
             """) == "3calledtrue"
    end

    test "is kept with names that start with two underscores" do
      assert encoded(~s|{ __typename = "Order", id = 1, amount = nil, b = 2 }|) ==
               ~s({"__typename":"Order","id":1,"amount":null,"b":2})
    end

    test "is merge's order, and a name without a value takes nothing away" do
      assert encoded("merge({ z = 1, m = 2 }, { y = 3, m = nil })") == ~s({"z":1,"m":2,"y":3})
      assert encoded("merge({ d = { q = 1 } }, { d = { b = 2 } })") == ~s({"d":{"q":1,"b":2}})

      assert encoded("setmetatable(merge({ z = 1 }, { y = 3, b = 2 }), {})") ==
               ~s({"z":1,"y":3,"b":2})

      assert text("return tostring(getmetatable(merge({ z = 1 })) == json.object)") == "true"
    end

    test "of a merged table stays with the keys a script adds to it" do
      assert text("""
             local o = merge({ z = 1, b = nil }, { y = 3, a = 2 })
             o.k, o.c, o.y = 5, 4, nil
             local bare = setmetatable(o, {})
             return json.encode(bare) .. json.encode(merge(bare, { b = 6 }))
             """) == ~s({"z":1,"b":null,"a":2,"c":4,"k":5}{"z":1,"b":6,"a":2,"c":4,"k":5})
    end

    test "is each constructor's own where others start or end the same" do
      assert text("""
             local o = {
               { a = 1, b = 2 }, { a = 1, b = 2, c = 3 }, { a = 1 }, { a = nil, b = 2 }, { b = 1, a = 2 },
               { a = 1, c = 3 }, { a = { a = 1, b = { a = 1, b = nil } }, b = 2 }, { a = 1, b = 2, d = 4, c = 3 },
             }
             local function f() return { a = 1, b = 2, c = nil }, { c = 1, b = 2 } end
             local x, y = f()
             return json.encode(o) .. json.encode(x) .. json.encode(y) .. json.encode({ a = 1, b = 2, a = 3 })
             """) ==
               ~s([{"a":1,"b":2},{"a":1,"b":2,"c":3},{"a":1},{"a":null,"b":2},{"b":1,"a":2},) <>
                 ~s({"a":1,"c":3},{"a":{"a":1,"b":{"a":1,"b":null}},"b":2},{"a":1,"b":2,"d":4,"c":3}]) <>
                 ~s({"a":1,"b":2,"c":null}{"c":1,"b":2}{"a":3,"b":2})
    end

    test "takes no memory to speak of in a long list of rows or a merge in a loop" do
      assert text("local t = { #{String.duplicate("{a=1,b=2},", 6000)} } return #t .. t[6000].b") ==
               "60002"

      assert text("""
             local all = {}
             for i = 1, 400 do all = merge(all, { ["k" .. i] = i }) end
             return tostring(all.k400)
             """) == "400"
    end

    test "is not kept with a computed key, a repeated one or a list item" do
      assert text("local k = 'c' return json.encode({ z = 1, [k] = 2, a = nil })") ==
               ~s({"c":2,"z":1})

      assert encoded("{ z = 1, a = 2, z = 3 }") == ~s({"a":2,"z":3})
      assert encoded("{ 5, z = 1, a = 2 }") == ~s({"1":5,"a":2,"z":1})
      assert encoded("{ z = 1, a = nil, 5 }") == ~s({"1":5,"z":1})
      assert encoded("{ z = 1, a = nil, table.unpack({}) }") == ~s({"z":1})
      assert encoded("{ z = 1, [2] = 2, a = nil }") == ~s({"2":2,"z":1})
      assert encoded(~s|{ z = 1, [now and "c" or "d"] = 2, a = nil }|) == ~s({"c":2,"z":1})
      assert encoded("{}") == "{}"
    end

    test "holds through garbage collections while tables are made and kept" do
      {wide, wide_json} =
        fields(
          Enum.map(1..50, &"k#{&1}"),
          fn {n, v} -> "#{n} = #{if rem(v, 5) == 0, do: "nil", else: v}" end,
          fn {n, v} -> ~s("#{n}":#{if rem(v, 5) == 0, do: "null", else: v}) end
        )

      assert text("""
             local out, keep = {}, {}
             for i = 1, 20000 do
               local o = { z = i, n = nil, w = #{wide}, l = { y = "s" .. i, x = omit_blank("") }, a = 1 }
               if i % 1000 == 0 then keep[#keep + 1] = o end
             end
             for i, o in ipairs(keep) do out[i] = json.encode(o) end
             return table.concat(out, "\\n")
             """) ==
               Enum.map_join(1000..20_000//1000, "\n", fn i ->
                 ~s({"z":#{i},"n":null,"w":#{wide_json},"l":{"y":"s#{i}"},"a":1})
               end)
    end
  end

  describe "a name without a value" do
    test "is null under any metatable, json.object too" do
      for metatable <- ["nil", "{}", "json.object", "json.array"] do
        assert encoded("setmetatable({ z = 1, n = nil, a = 2 }, #{metatable})") ==
                 ~s({"z":1,"n":null,"a":2})
      end
    end

    test "is null again once the value it got is removed" do
      assert text("local o = { b = 1, a = nil } o.a = 5 o.a = nil return json.encode(o)") ==
               ~s({"b":1,"a":null})
    end

    test "stays one through merge when no table gives it a value" do
      assert encoded("merge({ d = { q = 1, x = nil } }, { d = { y = 1, w = nil } })") ==
               ~s({"d":{"q":1,"x":null,"y":1,"w":null}})

      assert encoded("merge({ a = nil, b = 1 }, { a = 2 }, { a = nil })") == ~s({"a":2,"b":1})

      assert encoded("merge(merge({ a = nil }, { b = 1 }), { a = 3, c = nil })") ==
               ~s({"a":3,"b":1,"c":null})

      assert text("return tostring(merge({ a = nil }, { b = 1 }).a)") == "nil"

      {lua, json} =
        fields(Enum.map(1..40, &"k#{&1}"), fn {n, _} -> "#{n} = nil" end, fn {n, _} ->
          ~s("#{n}":null)
        end)

      assert encoded("merge(#{lua}, {})") == json
    end

    test "is null in JSON, and nothing to Lua" do
      assert encoded("{ b = 1, a = nil, c = json.null }") == ~s({"b":1,"a":null,"c":null})
      assert encoded("{ a = nil }") == ~s({"a":null})

      assert text("""
             local o, n = { a = nil, b = 1 }, 0
             for _ in pairs(o) do n = n + 1 end
             return n .. tostring(o.a) .. tostring(next({ a = nil })) .. #o
             """) == "1nilnil0"
    end

    test "takes its written place once it gets one" do
      assert text("local o = { a = nil, b = 1 } o.a = 5 o.z = 6 return json.encode(o)") ==
               ~s({"a":5,"b":1,"z":6})
    end

    test "is left out by omit_nulls, and by omit_blank" do
      assert encoded(~s|{ z = 1, b = nil }, { omit_nulls = "all" }|) == ~s({"z":1})

      assert encoded(~s|{ z = omit_blank(""), b = nil, c = omit_blank("x") }|) ==
               ~s({"b":null,"c":"x"})

      assert encoded("{ z = omit_blank(nil) }") == "{}"
    end

    test "left out by omit_blank takes its written place once it gets a value" do
      assert text("""
             local o = { b = 1, z = omit_blank(""), c = nil }
             local before = tostring(next({ q = omit_blank("") })) .. json.encode(o)
             o.z = 5
             o.a = 4
             return before .. json.encode(o)
             """) == ~s(nil{"b":1,"c":null}{"b":1,"z":5,"c":null,"a":4})
    end

    test "keeps a table an object when list items are added" do
      assert text("local o = { n = nil } o[1] = 'x' o[2] = 'y' return json.encode(o)") ==
               ~s({"n":null,"1":"x","2":"y"})
    end
  end

  describe "as data" do
    test "is null in a value result" do
      assert {:ok, _body, _summary, %{writes: [{%{name: "got"}, value}]}} =
               run("return { id = 1, name = nil }", %{"target" => @got})

      assert value.values == [{"id", 1}, {"name", nil}]
    end

    test "is null in a table inside outputs, and no output itself" do
      assert {:ok, _body, _summary, extras} =
               run(
                 ~s|outputs = { a = 1, b = nil, o = { z = 1, a = nil, l = { { b = nil } } } } return "x"|
               )

      assert %{"a" => 1, "o" => order} = outputs = extras.values["outputs"]
      refute Map.has_key?(outputs, "b")
      assert Jason.encode!(order) == ~s({"z":1,"a":null,"l":[{"b":null}]})
    end

    test "is null in a table inside the inputs of pipeline.call, and no input itself" do
      call = fn target, state, _time_left ->
        send(self(), {:called, target})
        {{:ok, %{view: %{}, current: nil, result: "done"}}, state}
      end

      run("return pipeline.call('p', { id = 1, page = nil, o = { n = nil } })", %{}, %{
        call_pipeline: %{run: call, state: nil}
      })

      assert_received {:called, {"p", inputs}}
      assert inputs == %{"id" => 1, "o" => %{"n" => nil}}
    end

    test "is null in a stored value, and no option itself" do
      assert text("""
             store.put("s", "k", { n = 1, gone = nil, o = { x = nil } }, { ttl = nil, if_absent = nil })
             store.update("s", "m", { mode = "merge", value = { a = 1, b = nil }, create_if_missing = true, ttl = nil })
             return json.encode({ k = store.get("s", "k"), m = store.get("s", "m"), d = store.get("s", "none", { default = nil }) })
             """) ==
               ~s({"k":{"gone":null,"n":1,"o":{"x":null}},"m":{"a":1,"b":null},"d":{"default":null}})
    end
  end

  test "Stream mode: head, each and tail write the order and the nulls" do
    source = """
    stream { from = "items", omit_empty = true }
    function head(h) return { z = h.z, none = nil, a = 1 } end
    function each(item) return { q = item.q, n = nil, e = {}, b = 1 } end
    function tail() return { y = nil, c = 2 } end
    """

    step =
      PluginTest.step!(Lua54, %{"direction" => "request", "source" => source, "mode" => "stream"})

    context =
      PluginTest.context(%{
        adapter: step.adapter,
        phase: :request_body,
        side: :request,
        tenant_id: "written-stream"
      })

    for pieces <- [
          [~s({"z":1,"items":[{"q":1},{"q":2}]})],
          ~w({"z":1,"items":[{"q":1} ,{"q":2}]})
        ] do
      assert {:ok, first, filter} = CallAdapter.stream_init(Lua54, step.opts, context)

      {out, filter} =
        Enum.reduce(pieces, {[first], filter}, fn piece, {out, filter} ->
          assert {:ok, more, filter} = CallAdapter.stream_chunk(piece, filter)
          {[out, more], filter}
        end)

      assert {:ok, last, _summary} = CallAdapter.stream_finish(filter)

      assert IO.iodata_to_binary([out, last]) ==
               ~s({"z":1,"none":null,"a":1,"items":[{"q":1,"n":null,"b":1},{"q":2,"n":null,"b":1}],"y":null,"c":2})
    end
  end

  describe "to a script a written table is a plain one" do
    test "without a metatable, or a name of ours among the globals" do
      assert text("return tostring(getmetatable({ a = 1 })) .. tostring({ a = 1 }):sub(1, 6)") ==
               "niltable:"

      names =
        text(
          "local n = {} for k in pairs(_G) do n[#n + 1] = tostring(k) end return table.concat(n, ' ')"
        )

      refute names =~ "__"
      refute names =~ "written"
    end

    test "and operators and calls fail on it as on any" do
      for expression <- [
            "{ a = 1 } + 1",
            "{ a = 1 } .. 'x'",
            "{ a = 1 } < { a = 1 }",
            "({ a = 1 })()"
          ] do
        plain = String.replace(expression, "{ a = 1 }", "t")

        assert error("return #{expression}") ==
                 String.replace(
                   error("local t = {} t.a = 1 return " <> plain),
                   " (local 't')",
                   ""
                 )
      end
    end

    test "gives one result for a call, and runs its values in order" do
      assert text("""
             local log = ""
             local function f(x) log = log .. x return x, "more" end
             local o = { c = f("1"), a = f("2"), b = f("3") }
             return log .. json.encode(o)
             """) == ~s(123{"c":"1","a":"2","b":"3"})
    end

    test "and errors in and after it name their line" do
      assert error("local o = {\n  a = 1,\n  b = nofn(),\n  c = 2,\n}") =~ ~r/^line 3: /
      assert error("local o = {\n  a = 1,\n  b = nil,\n}\nlocal x = o.b.c") =~ ~r/^line 5: /
      assert error("local o = {\n  a = 1,\n  a = 1 }\nerror('x')") == "line 4: x"
    end
  end

  test "obj, arr and decoded objects write what they did" do
    assert encoded(~s|obj("z", nil, "a", omit_blank(""), "m", arr(nil, 1))|) ==
             ~s({"z":null,"m":[null,1]})

    assert text("""
           local o = json.decode('{"z":1,"m":null,"a":2}')
           o.z = nil
           o.k = 1
           o.b = 1
           return json.encode(o) .. tostring(getmetatable(o) == json.object)
           """) == ~s({"m":null,"a":2,"b":1,"k":1}true)
  end
end
