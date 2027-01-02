defmodule Alternera.Plugins.Lua54StreamTest do
  @moduledoc """
  Stream mode through the real module: the body of a Stream script in
  pieces of any size, as the proxy feeds it, and held.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Provisional.Store
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Lua54
  alias Alternera.PluginWasmFramework.Language

  @pieces [1, 7, 4096, 1_000_000]

  defp step(source, settings \\ %{}) do
    PluginTest.step!(
      Lua54,
      Map.merge(%{"direction" => "request", "source" => source, "mode" => "stream"}, settings)
    )
  end

  defp opts(source, settings \\ %{}) do
    step(source, settings).opts
  end

  defp refusal(source, settings \\ %{}) do
    settings =
      Map.merge(%{"direction" => "request", "source" => source, "mode" => "stream"}, settings)

    assert {:error, [_message]} = Lua54.init(settings)
    assert [error] = Language.errors(Lua54.language(), settings)
    {error.key, error.message}
  end

  defp context(step, more \\ %{}) do
    phase = if step.opts.direction == :request, do: :request_body, else: :response_body

    base = %{
      adapter: step.adapter,
      phase: phase,
      side: step.opts.direction,
      tenant_id: "lua54-stream-#{inspect(self())}"
    }

    PluginTest.context(Map.merge(base, more))
  end

  # What the stream sent and how it ended, as a list of pieces or a body cut
  # into pieces of `size`.
  defp stream(step, body, size \\ 7, more \\ %{})

  defp stream(step, body, size, more) when is_binary(body),
    do: stream(step, cut(body, size), size, more)

  defp stream(step, pieces, _size, more) do
    case CallAdapter.stream_init(Lua54, step.opts, context(step, more)) do
      {:ok, first, filter} -> feed(pieces, [first], filter)
      other -> {[], other}
    end
  end

  defp feed([], out, filter) do
    case CallAdapter.stream_finish(filter) do
      {:ok, last, summary} -> {text([out, last]), {:ok, Map.delete(summary, :memory)}}
      {:skip, last, reason} -> {text([out, last]), {:skip, reason}}
      other -> {text(out), other}
    end
  end

  defp feed([piece | rest], out, filter) do
    case CallAdapter.stream_chunk(piece, filter) do
      {:ok, more, filter} -> feed(rest, [out, more], filter)
      other -> {text(out), other}
    end
  end

  defp text(out), do: IO.iodata_to_binary(out)

  defp cut(<<>>, _size), do: []
  defp cut(body, size) when byte_size(body) <= size, do: [body]

  defp cut(body, size) do
    <<piece::binary-size(^size), rest::binary>> = body
    [piece | cut(rest, size)]
  end

  # The same answer whatever the pieces, and for a held body.
  defp every_way(source, body, settings \\ %{}) do
    step = step(source, settings)
    [answer | rest] = Enum.map(@pieces, &stream(step, body, &1))
    assert Enum.all?(rest, &(&1 == answer)), inspect([answer | rest], limit: :infinity)
    answer
  end

  @each "function each(item) return item end"

  describe "the elements" do
    test "each gets every element and its return is sent in its place" do
      source = "function each(item) return { id = item.id, twice = item.id * 2 } end"

      assert every_way(source, ~s( [ {"id":1} , {"id":2},{"id":3}\n] \n)) ==
               {~s([{"id":1,"twice":2},{"id":2,"twice":4},{"id":3,"twice":6}]),
                {:ok, %{records: 3, dropped: 0}}}
    end

    test "nil leaves an element out, first, last or all of them" do
      source = "function each(n) if n % 2 == 0 then return n end end"
      assert every_way(source, "[1,2,3,4,5]") == {"[2,4]", {:ok, %{records: 5, dropped: 3}}}
      assert every_way(source, "[1,3]") == {"[]", {:ok, %{records: 2, dropped: 2}}}
      assert every_way(source, "[]") == {"[]", {:ok, %{records: 0, dropped: 0}}}
      assert every_way(source, " [ ] ") == {"[]", {:ok, %{records: 0, dropped: 0}}}
    end

    test "every kind of element, its text cut anywhere" do
      body = ~S([null,true,"a,]}\"[","\\",{"k":"]"},[1,[2,{"x":[]}]],-1.5e3,"é∑😀",{}, [] ])
      {out, {:ok, summary}} = every_way(@each, body)
      assert Jason.decode!(out) == Jason.decode!(body)
      assert summary == %{records: 10, dropped: 0}
    end

    test "the keys keep their order" do
      body = ~S([{"z":1.5,"a":9007199254740993,"m":{"c":1,"b":2}}])
      assert {^body, {:ok, _summary}} = every_way(@each, body)
    end

    test "what each changes outside itself is not for the next part" do
      source = """
      local seen = 0
      function each(item) seen = seen + 1 return seen end
      """

      # A piece a call: the script starts again with each.
      assert {"[1,1]", {:ok, _summary}} = stream(step(source), ["[1,", "2]"])
    end
  end

  describe "an array inside the body" do
    @body ~s({"a":1,"data":{"b":2,"rows":[{"n":1},{"n":2}],"c":3},"d":4})

    test "without head and tail only the objects on the way are sent" do
      source = ~s|stream { from = "$.data.rows" } #{@each}|

      assert every_way(source, @body) ==
               {~s({"data":{"rows":[{"n":1},{"n":2}]}}),
                {:ok, %{records: 2, dropped: 0, keys_after_left_out: true}}}
    end

    test "renamed, and sent alone" do
      assert {~s({"data":{"lines":[{"n":1},{"n":2}]}}), {:ok, _}} =
               every_way(~s|stream { from = "$.data.rows", as = "lines" } #{@each}|, @body)

      assert {~s([{"n":1},{"n":2}]), {:ok, _}} =
               every_way(~s|stream { from = "$.data.rows", as = "$" } #{@each}|, @body)
    end

    test "head and tail get the keys around it, tail the counts and head's too" do
      source = """
      stream { from = "$.data.rows" }
      local seen
      function head(h) seen = h.a h.head = true return h end
      function each(item) if item.n > 1 then item.a = seen return item end end
      function tail(t, stats, h)
        t.total = stats.records
        t.left_out = stats.dropped
        t.before = h.a
        return t
      end
      """

      {out, {:ok, summary}} = every_way(source, @body)
      assert summary == %{records: 2, dropped: 1}

      assert Jason.decode!(out) == %{
               "a" => 1,
               "head" => true,
               "data" => %{"b" => 2, "rows" => [%{"n" => 2, "a" => 1}], "c" => 3},
               "d" => 4,
               "total" => 2,
               "left_out" => 1,
               "before" => 1
             }
    end

    test "a tail of two parameters, and hooks that return nothing" do
      source = """
      stream { from = "$.data.rows" }
      function head(h) end
      function each(item) return item.n end
      function tail(t, stats) end
      """

      assert {~s({"data":{"rows":[1,2]}}), {:ok, _}} = every_way(source, @body)
    end

    test "head's return is refused when the array is sent alone" do
      source =
        ~s|stream { from = "$.data.rows", as = "$" } #{@each} function head(h) return h end|

      assert {"", {:error, :invalid_result, message}} = stream(step(source), @body)
      assert message =~ "head returns nil when the array is sent alone"
    end

    test "nulls and empty containers are left out as the line says" do
      source = """
      stream { from = "$.rows", omit_nulls = "all", omit_empty = true }
      function head(h) return h end
      function each(item) return item end
      """

      body = ~s({"x":null,"y":{},"z":1,"rows":[{"a":null,"b":[null,1]},{"c":{}},null,{"d":2}]})

      assert every_way(source, body) ==
               {~s({"z":1,"rows":[{"b":[1]},{"d":2}]}), {:ok, %{records: 4, dropped: 2}}}
    end
  end

  describe "a body that is no such array" do
    test "goes on as it came and the step is skipped" do
      for {source, body, reason} <- [
            {@each, ~s( {"rows":[1]}), :each_not_an_array},
            {@each, "plain text", :each_not_an_array},
            {@each, "  \n ", :not_json},
            {@each, "", :not_json},
            {~s|stream { from = "$.rows" } #{@each}|, ~s({"other":[1]}), :records_not_found},
            {~s|stream { from = "$.rows" } #{@each}|, ~s({"rows":{"a":1}}), :records_not_found},
            {~s|stream { from = "$.rows" } #{@each}|, ~s({"a":1), :records_not_found},
            {~s|stream { from = "$.rows" } #{@each}|, "[1]", :records_not_found}
          ] do
        assert every_way(source, body) == {body, {:skip, reason}}, body
      end
    end

    test "one that stops being it fails the step" do
      for {body, reason} <- [
            {"[1,2", "array_not_closed"},
            {"[1,", "array_not_closed"},
            {"[", "array_not_closed"},
            {~s(["abc), "array_not_closed"},
            {"[1,]", "array"},
            {"[,1]", "array"},
            {"[1}", "array"},
            {"[1 2]", "element"},
            {"[1,nope]", "element"},
            {~s([{"a":}]), "element"},
            {"[1] x", "text_after_array"},
            {"[1]]", "text_after_array"}
          ] do
        for size <- @pieces do
          assert {_sent, {:error, :malformed_body, message}} = stream(step(@each), body, size)
          assert message == "the body stopped being a JSON array (#{reason})", body
        end
      end
    end

    test "keys around it that do not decode fail a script that reads them" do
      hooks = ~s|stream { from = "$.rows" } #{@each} function tail(t) return t end|

      assert {_sent, {:error, :malformed_body, message}} =
               stream(step(hooks), ~s({"rows":[1],"a":}))

      assert message =~ "the keys after the array do not decode"
    end
  end

  describe "the setup" do
    test "runs once as far as the outside sees" do
      source = """
      stream { from = "$.rows" }
      local id, at, dice = uuid(), now(), math.random(1000000)
      store.put("setup", "runs", (store.get("setup", "runs") or 0) + 1)
      function head(h) h.id = id h.runs = store.get("setup", "runs") return h end
      function each(item) return { id, at, dice } end
      function tail(t, stats) return { id = id, runs = store.get("setup", "runs") } end
      """

      body = Jason.encode!(%{"rows" => Enum.to_list(1..50)})
      {out, {:ok, %{records: 50}}} = stream(step(source), body, 5)
      out = Jason.decode!(out, objects: :ordered_objects)
      assert [{"id", id}, {"runs", 1}, {"rows", rows}, {"id", id}, {"runs", 1}] = out.values
      assert [[^id, _at, _dice]] = Enum.uniq(rows)
    end

    test "each has random numbers and a clock of its own" do
      source = "math.random() function each(item) return uuid() end"
      {out, {:ok, _}} = stream(step(source), Jason.encode!(Enum.to_list(1..30)), 9)
      assert out |> Jason.decode!() |> Enum.uniq() |> length() == 30
    end

    test "that does not run the same way again is refused, and writes nothing twice" do
      source = """
      store.put("s", tostring({}), 1)
      function each(item) return item end
      """

      # A table's address is its key, not the same with a setup log given.
      step = step(source)
      context = context(step)

      capture_log(fn ->
        assert {"[1", {:error, type, message}} = stream(step, ["[1,", "2]"], 9, context)
        assert to_string(type) == "script_error"
        assert message =~ "did not run the same way for each batch"
      end)

      assert {:ok, [_one], _more} = Store.entries(context.tenant_id, "s")
    end

    test "over its room is refused in words that say what to do" do
      source = """
      local big = store.get("s", "big")
      function each(item) return #big end
      """

      step = step(source)
      context = context(step)
      :ok = put(context, "big", String.duplicate("x", 1_100_000))
      assert {"", {:error, type, message}} = stream(step, "[1]", 9, context)
      assert type in [:script_error, "script_error"]
      assert message =~ "is over 1024 KB in all"
      assert message =~ "read it in each"
    end

    test "with large keys before the array is refused before the first element" do
      source = ~s|stream { from = "$.rows" } #{@each} function head(h) return h end|
      body = ~s({"big":"#{String.duplicate("x", 1_100_000)}","rows":[1,2]})
      assert {"", {:error, :script_error, message}} = stream(step(source), body, 65_536)
      assert message =~ "over the 1024 KiB there is room for"
      assert message =~ "1075 KiB of keys before the array for head"
      assert message =~ "switch to Full body"

      # Without head they are only passed by.
      source = ~s|stream { from = "$.rows" } #{@each}|
      assert {~s({"rows":[1,2]}), {:ok, _}} = stream(step(source), body, 65_536)
    end

    test "of a middle size is used by batches as long as it" do
      source = """
      stream { from = "$.rows" }
      function head(h) big = #h.big end
      function each(item) return { item, big } end
      """

      rows = Enum.to_list(1..40_000)
      body = ~s({"big":"#{String.duplicate("x", 300_000)}","rows":#{Jason.encode!(rows)}})
      step = step(source, %{"memory_limit" => %{"mode" => "flat", "mib" => 16}})
      {out, {:ok, %{records: 40_000}}} = stream(step, body, 16_384)
      assert Jason.decode!(out)["rows"] == Enum.map(rows, &[&1, 300_000])
    end
  end

  # A large value, as an earlier step would store it.
  defp put(context, key, value), do: Store.put(context.tenant_id, "s", key, value, [])

  describe "a large element" do
    test "goes through, cut into many pieces" do
      big = Jason.encode!(%{"text" => String.duplicate("long ", 400_000), "n" => 1})
      body = "[1,#{big},2]"

      step =
        step("function each(i) if type(i) == 'table' then return #i.text end return i end", %{
          "memory_limit" => %{"mode" => "flat", "mib" => 32}
        })

      assert {"[1,2000000,2]", {:ok, %{records: 3, dropped: 0}}} = stream(step, body, 16_384)
    end

    test "over 16 MiB fails the step" do
      step = step(@each, %{"memory_limit" => %{"mode" => "flat", "mib" => 64}})
      piece = String.duplicate("x", 1_048_576)
      pieces = ["[1,\"" | List.duplicate(piece, 17)]
      assert {"[1", {:error, :malformed_body, message}} = stream(step, pieces)
      assert message == "the body stopped being a JSON array (element_too_large)"
    end

    test "over the step's memory limit says which setting to raise" do
      big = Jason.encode!(String.duplicate("x", 6_000_000))

      capture_log(fn ->
        assert {_sent, {:error, :memory_limit, message}} = stream(step(@each), "[#{big}]", 65_536)
        assert message =~ "Memory limit"
      end)
    end
  end

  describe "a script that fails" do
    test "in each, with its line and nothing more sent" do
      source = "function each(n)\n  if n == 3 then error('no threes') end\n  return n\nend"

      capture_log(fn ->
        assert {"[1,2", {:error, type, message}} = stream(step(source), ["[1,2,", "3,4]"])
        assert to_string(type) == "script_error"
        assert message =~ "no threes"
        assert message =~ "2"
      end)
    end

    test "with fail(), in its own words" do
      source = "function each(n) fail('bad_row', 'row ' .. n, 422) end"

      capture_log(fn ->
        assert {"", {:error, "bad_row", "row 1"}} = stream(step(source), "[1,2]", 99)
      end)
    end

    test "by returning what JSON cannot hold" do
      source = "function each(n) return function() end end"

      capture_log(fn ->
        assert {"", {:error, :invalid_result, message}} = stream(step(source), "[1]")
        assert message =~ "each returned what JSON cannot hold"
      end)
    end

    test "on the whole body, which it never has" do
      source = "local r = req\nfunction each(n) return r.body end"

      capture_log(fn ->
        assert {"", {:error, _type, message}} = stream(step(source), "[1]")
        assert message =~ "req.body is not available in Stream mode"
      end)
    end

    test "by never ending, within the step's time" do
      step = step("function each(n) while true do end end")

      capture_log(fn ->
        {time, outcome} = :timer.tc(fn -> stream(step, "[1]", 99, %{time_left_ms: 400}) end)
        assert {"", {:error, :timeout, _message}} = outcome
        assert time < 3_000_000
      end)
    end

    test "a secret it read is in no message, nor one read parts ago" do
      source = """
      local v = store.get("kitsecret", "k")
      function each(n) if n == 9 then error("saw " .. v) end return n end
      """

      step = step(source)
      tenant = "lua54-stream-secret"
      :ok = PluginTest.secret_store(tenant, "kitsecret")
      Store.put(tenant, "kitsecret", "k", "hidden-value", [])

      log =
        capture_log(fn ->
          assert {"[1,2", {:error, _type, message}} =
                   stream(step, ["[1,", "2,", "9]"], 9, %{tenant_id: tenant})

          assert message =~ "read from a secret store, so its message is withheld"
          refute message =~ "hidden-value"
        end)

      refute log =~ "hidden-value"
    end
  end

  describe "a held body" do
    test "gives the same" do
      step =
        PluginTest.step!(Lua54, %{
          "direction" => "request",
          "source" => "function each(n) return n + 1 end",
          "mode" => "stream"
        })

      context = context(step)
      body = Jason.encode!(Enum.to_list(1..20_000))

      assert {:ok, out, %{records: 20_000, dropped: 0}, _writes} =
               held(PluginTest.run_step(step, :request_body, body, context))

      assert Jason.decode!(out) == Enum.to_list(2..20_001)

      assert {:skip, :each_not_an_array} =
               PluginTest.run_step(step, :request_body, ~s({"a":1}), context)
    end
  end

  defp held({:ok, out, summary}), do: {:ok, out, summary, []}
  defp held(other), do: other

  describe "saving" do
    test "the mode is the one set, or the source's" do
      init = fn settings -> Lua54.init(Map.put(settings, "direction", "request")) end
      assert {:ok, %{mode: :stream, stream: %{path: []}}} = init.(%{"source" => @each})
      assert {:ok, %{mode: :full_body, stream: nil}} = init.(%{"source" => "return req.body"})
      assert Lua54.stream_hold(opts(@each)) == nil
      {:ok, full} = init.(%{"source" => "return req.body"})
      assert Lua54.stream_hold(full) =~ "Full body mode"
    end

    test "a script that does not fit its mode is refused" do
      assert {["source"], message} = refusal("return req.body")
      assert message =~ "defines no function each"
      assert {["source"], message} = refusal(@each, %{"mode" => "full_body"})
      assert message =~ "in Full body mode but defines each"
      assert {["source"], message} = refusal("stream {} return 1", %{"mode" => "full_body"})
      assert message =~ "declares stream but defines no function each"
    end

    test "what a stream cannot do is refused" do
      hook = "#{@each} function head(h) end"

      for {source, settings, key, words} <- [
            {hook, %{}, "source", "name the array with stream { from"},
            {~s|stream { from = "$.a", as = "$" } #{@each} function tail(t) end|, %{}, "source",
             "remove tail"},
            {~s|stream { as = "x" } #{@each}|, %{}, "source", "has no name to change"},
            {~s|stream { from = "$.a[0]" } #{@each}|, %{}, "source", "names object keys only"},
            {~s|stream { omit_nulls = "some" } #{@each}|, %{}, "source", "omit_nulls"},
            {"function each(i) return req.body end", %{}, "source", "the whole body"},
            {~s|function each(i) return pipeline.call("x") end|, %{}, "source",
             "cannot call a pipeline"},
            {@each, %{"reads_body" => false}, "reads_body", "leave reads_body out"},
            {@each, %{"target" => %{"in" => "vars", "name" => "x"}}, "targets",
             "a stream replaces the body it streams"},
            {@each,
             %{
               "targets" => [
                 %{"output" => "outputs", "key" => "a", "to" => %{"in" => "vars", "name" => "x"}}
               ]
             }, "targets", "cannot write outputs rows"}
          ] do
        assert {[^key], message} = refusal(source, settings)
        assert message =~ words
      end
    end

    test "the starters save and pass the body on" do
      for {direction, side} <- [{"request", :request}, {"response", :response}] do
        source = Lua54.language().stream.starter[side]
        step = step(source, %{"direction" => direction})
        assert {~s([{"a":null},{"b":[]}]), {:ok, _}} = stream(step, ~s([{"a":null},{"b":[]}]))
      end
    end
  end

  test "a head the save cannot see is not run, in the tail either" do
    source = """
    stream { from = "$.r" }
    local function f(h) store.put("s", "ran", 1) return h end
    head = f
    function each(i) return i end
    function tail(t, stats, h) return obj("a", h.a, "ran", store.get("s", "ran", 0)) end
    """

    assert {~s({"r":[1,2],"a":7,"ran":0}), {:ok, _summary}} =
             every_way(source, ~s({"a":7,"r":[1,2]}))
  end

  test "a seed of the setup's own is one for the whole body" do
    source = """
    math.randomseed()
    local t = {}
    for i = 1, 2000 do t[i] = { k = i % 3, id = i } end
    table.sort(t, function(a, b) return a.k < b.k end)
    local v = math.random(1000000000) .. "," .. t[700].id
    function each() return v end
    """

    step = step(source)
    {:ok, [], {filter, state}} = CallAdapter.stream_init(Lua54, step.opts, context(step))
    {:ok, first, state} = filter.chunk("[1,", state)
    # Lua seeds from the clock's second.
    Process.sleep(1_100)
    {:ok, second, _state} = filter.chunk("2,", state)
    assert "[" <> value = text(first)
    assert text(second) == "," <> value
  end

  test "tail may not write the array's new name either" do
    source = """
    stream { from = "$.rows", as = "lines" }
    function each(i) return i end
    function tail(t) return t end
    """

    capture_log(fn ->
      {_sent, {:error, :invalid_result, message}} =
        stream(step(source), ~s({"rows":[1],"lines":5}))

      assert message =~ ~s(tail must not return "lines")
    end)
  end

  test "elements of 150 KB fit the default memory limit however they are cut" do
    row = ~s({"id":1234,"name":"a name","total":12.5,"ok":true})
    element = "[" <> Enum.map_join(1..3_000, ",", fn _nth -> row end) <> "]"
    body = "[" <> Enum.join([element, element, element], ",") <> "]"
    step = step(@each)

    for size <- [16_384, 40_000, 65_536],
        do: assert({^body, {:ok, %{records: 3}}} = stream(step, body, size))
  end

  test "stream called in a Full body script, where the save cannot see it, says so" do
    step =
      PluginTest.step!(Lua54, %{
        "direction" => "request",
        "source" => ~s|local s = stream s {} return "x"|
      })

    capture_log(fn ->
      assert {:error, _type, message} =
               PluginTest.run_step(step, :request_body, "b", context(step))

      assert message =~ "is for a step in Stream mode"
    end)
  end
end
