defmodule Alternera.Plugins.Lua54ReuseTest do
  @moduledoc """
  An instance used again shows a call nothing of an earlier one
  (`alternera_reset`, `guest/lua54_guest.c`). Each case leaves something behind in
  the one way it names; a probe then looks everywhere such things end up
  and must see what it sees in a fresh instance. A case also says whether
  the instance is kept: what ordinary scripts do must not cost it.
  """
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Test.OneHost

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built: #{elem(Binary.available(), 1)}"
  end

  @module Path.expand("../priv/lua54.wasm", __DIR__)
  @body ~s({"orderId":"ord-000123","secret":"of the call before"})
  @env %{steps: %{"a" => %{"secret" => "PREVIOUS"}}}

  @probe ~S"""
  local ok,e=pcall(fail,"x","y")
  local out={tostring(kept),string.upper("x"),tostring(string.rep),tostring(map),tostring(store),tostring(math.kept),tostring(json.kept),tostring(store.kept),("abc"):sub(1,1),tostring(#"abc"),tostring(json.nope),tostring(nope),tostring(json.null.kept),tostring(json.object.kept),tostring(json.array.kept),tostring(json.array.__index),tostring(json.array.__gc),tostring(arr(1).zz),tostring(getmetatable(e).kept),tostring(e),json.encode({1,"b"}),tostring(rawget(_G,1)),tostring(getmetatable(_G)),tostring(getmetatable(json))}
  local n=0 for k in pairs(_G) do n=n+1 end
  local s=table.concat(out,"|").."|"..n
  return (string.gsub(s,"0x%x+","PTR"))
  """

  # {what is left behind, the script, whether its instance is kept}
  @cases [
    {"global", ~S|kept = string.sub(req.body,1,30); return "a"|, true},
    {"replace lib fn",
     ~S|string.upper=function() return "HIJACK" end; json.encode=function() return "HIJACK" end; return "a"|,
     true},
    {"remove lib fn", ~S|string.rep=nil; map=nil; store=nil; return "a"|, true},
    {"add to lib",
     ~S|math.kept=string.sub(req.body,1,30); json.kept=math.kept; store.kept=math.kept; return "a"|,
     true},
    {"string metatable",
     ~S|local m=getmetatable(""); m.__index=function(s,k) return "HIJACK" end; m.__len=1; return "a"|,
     true},
    {"metatable on lib",
     ~S|setmetatable(json,{__index=function() return "HIJACK" end}); setmetatable(_G,{__index=function(t,k) return "HIJACK" end}); return "a"|,
     true},
    {"write into markers",
     ~S|json.null.kept="HIJACK"; json.object.kept="HIJACK"; json.array.kept="HIJACK"; json.array.__index=function() return "HIJACK" end; return "a"|,
     true},
    {"error metatable",
     ~S|local ok,e=pcall(fail,"x","y"); getmetatable(e).kept="HIJACK"; getmetatable(e).__tostring=function() return "HIJACK" end; return "a"|,
     true},
    {"finalizer",
     ~S|setmetatable({}, {__gc=function() string.upper=function() return "HIJACK" end kept="HIJACK" end}); return "a"|,
     false},
    {"finalizer via marker",
     ~S|json.array.__gc=function() kept="HIJACK" end; local t=setmetatable({},json.array); t=nil; return "a"|,
     false},
    {"encoded text", ~S|return json.encode({a=1})|, true},
    {"error", ~S|kept="HIJACK"; error("boom")|, true},
    {"fail", ~S|kept="HIJACK"; fail("t","m",400)|, true},
    {"steps view", ~S|local s=steps.a; kept=s.secret; return "a"|, true},
    {"self-made globals via rawset",
     ~S|rawset(_G,"kept","HIJACK"); rawset(_G,1,"HIJACK"); return "a"|, true},
    {"reads the body", ~S|local t=json.decode(req.body); return t.orderId|, true},
    {"finalizer after body",
     ~S|local b=req.body; setmetatable({}, {__gc=function() kept="HIJACK" end}); return "a"|,
     false},
    {"big garbage", ~S|local t={} for i=1,200000 do t[i]={i} end return "a"|, false},
    {"metatables of what a call is given",
     ~S|for _,t in ipairs{vars,steps,input,context,outputs,json.decode("{}"),json.decode("[1]"),arr()} do local m=getmetatable(t) if type(m)=="table" then m.kept="HIJACK" m.__index=function() return "HIJACK" end end end return "a"|,
     true},
    {"deep in a library", ~S|local t=utf8; t.char=nil; t.kept="HIJACK"; utf8=nil; return "a"|,
     true}
  ]

  setup do
    {:ok, module} = Modules.load(@module, Runtime.Port)
    %{host: OneHost.start(module.prepared)}
  end

  defp run(host, source, opts \\ []),
    do: OneHost.run(host, source, [label: :step, body: @body, env: @env] ++ opts)

  for {name, source, kept?} <- @cases do
    @source source
    @kept kept?
    test "nothing of it reaches the next call: #{name}", %{host: host} do
      {clean, false} = OneHost.run(host, @probe, body: @body, env: @env)
      assert {:returned, {:raw, _text}, _type, _outputs} = clean

      {first, false} = run(host, @source)

      for _round <- 1..3 do
        assert {^clean, @kept} = run(host, @probe)
        # A probe keeps its instance, so the script meets a used one.
        assert {^first, true} = run(host, @source)
      end
    end
  end

  test "a call stopped at its deadline takes its instance with it", %{host: host} do
    {_reply, false} = run(host, "return 1")
    assert {:timeout, true} = run(host, "while true do end", limits: %{timeout_ms: 50})
    assert {_reply, false} = run(host, "return 1")
  end

  # The interpreter has no time checks of its own: these are stopped in its
  # loop, in the runtime's memory copies, in a pattern and under a pcall.
  test "whatever a script is doing at its deadline, the process serves on", %{host: host} do
    for source <- [
          ~S|local b = ("x"):rep(3000000) while true do local s = b .. "y" end|,
          ~S|return (("a"):rep(40)):find(("a*"):rep(40) .. "b")|,
          ~S|while true do pcall(function() while true do error({}) end end) end|
        ],
        timeout_ms <- [20, 45] do
      assert {:timeout, _reused?} = run(host, source, limits: %{timeout_ms: timeout_ms})
      assert {{:returned, _one, _type, _outputs}, false} = run(host, ~S|return "1"|)
    end
  end

  # A caught error is an object in a heap of the runtime's own, whose growth
  # says nothing about the script's memory.
  test "a script that caught an error is stopped at its deadline too", %{host: host} do
    caught = "pcall(function() error({}) end) "

    for source <- [
          caught <> "while true do end",
          caught <> "local t = {} while true do t[1] = (t[1] or 0) + 1 end",
          "for i = 1, 2000 do " <> caught <> "end while true do end"
        ] do
      {us, result} =
        :timer.tc(fn -> run(host, source, limits: %{timeout_ms: 100}) end)

      assert {:timeout, _reused?} = result
      assert us < 1_000_000
      assert {{:returned, _one, _type, _outputs}, false} = run(host, ~S|return "1"|)
    end
  end

  test "so does one cancelled inside a host call", %{host: host} do
    {_reply, false} = run(host, "return 1")
    call = ~S|return store.get("s", "k")|
    assert {:timeout, true} = run(host, call, answer: fn _op, _arg -> :cancel end)
    assert {_reply, false} = run(host, "return 1")
  end

  test "and one that was refused memory", %{host: host} do
    {_reply, false} = run(host, "return 1")
    limits = %{memory_bytes: 8 * 1_048_576}

    assert {:allocation_refused, true} =
             run(host, ~S|local t = {} for i = 1, 1e9 do t[i] = {i} end|, limits: limits)

    assert {_reply, false} = run(host, "return 1")
  end

  # The same script both times: what stays with the compiled script itself.
  test "a script that assigns _ENV finds its own again", %{host: host} do
    source =
      ~S|if kept then return "old" end _ENV = setmetatable({kept = true}, {__index = _G}) return "new"|

    for n <- 1..4 do
      assert {{:returned, {:raw, "new"}, _type, _outputs}, reused?} = run(host, source)
      assert reused? == n > 1
    end
  end

  test "a refusal a script caught does not explain a later call's error", %{host: host} do
    source =
      ~S|if vars.n == 1 then return tostring(pcall(string.rep, "x", 200000000)) end error("not enough memory", 0)|

    call = &OneHost.run(host, source, label: :step, env: %{vars: %{"n" => &1}})
    assert {{:returned, {:raw, "false"}, _type, _outputs}, false} = call.(1)
    assert {{:script_error, "not enough memory", _line, _outputs}, false} = call.(2)
  end

  test "a script that fits its memory limit fits it in every call", %{host: host} do
    source = ~S|local t = json.decode(req.body) return json.encode(t)|
    limits = %{memory_bytes: 4 * 1_048_576}

    for lines <- [1_000, 2_000, 3_000, 4_000, 5_000] do
      body =
        Jason.encode!(for(i <- 1..lines, do: %{id: i, name: "line #{i}", tags: ["a", "b"]}))

      for _call <- 1..25 do
        assert {{:returned, _value, _type, _outputs}, _reused?} =
                 OneHost.run(host, source, body: body, label: :step, limits: limits)
      end
    end
  end

  test "host calls are answered anew in each call", %{host: host} do
    call = ~S|return store.get("s", "k")|

    for n <- 1..20 do
      answer = fn "store.get", _arg -> ~s(["value #{n}"]) end

      assert {{:returned, {:raw, text}, _type, _outputs}, reused?} =
               run(host, call, answer: answer)

      assert text == "value #{n}"
      assert reused? == n > 1
    end
  end

  test "each call reads its own body, variables and random numbers", %{host: host} do
    texts =
      for n <- 1..50 do
        opts = [body: ~s({"n":#{n}}), env: %{vars: %{"v" => n}}, label: :step]

        {{:returned, {:raw, text}, _type, _outputs}, reused?} =
          OneHost.run(
            host,
            ~S|return req.body .. " " .. math.tointeger(vars.v) .. " " .. math.random(1, 1e15)//1|,
            opts
          )

        assert reused? == n > 1
        assert [body, var, random] = String.split(text, " ")
        assert {body, var} == {~s({"n":#{n}}), to_string(n)}
        random
      end

    assert length(Enum.uniq(texts)) == 50
  end

  test "an instance does not grow over many calls", %{host: host} do
    source =
      ~S|local t = json.decode(req.body) return json.encode({lines = map(t.lines, function(l) return obj("i", l.id, "n", l.name, "t", l.tags) end)})|

    body =
      Jason.encode!(%{lines: for(n <- 1..60, do: %{id: n, name: "line #{n}", tags: ["a", "b"]})})

    for n <- 1..3_000 do
      assert {{:returned, _value, _type, _outputs}, reused?} =
               OneHost.run(host, source, body: body, label: :step)

      # Kept until its last: one past 4 MiB would be thrown away.
      assert reused? == n > 1
    end
  end

  describe "which instance a call reaches" do
    defp reused?(host, opts), do: elem(OneHost.run(host, "return 1", opts), 1)

    test "only one kept under its own label", %{host: host} do
      refute reused?(host, label: :a)
      assert reused?(host, label: :a)
      refute reused?(host, label: :b)
      refute reused?(host, [])
      assert reused?(host, label: :a)
    end

    test "the four labels used last are kept", %{host: host} do
      for label <- [:a, :b, :c, :d], do: refute(reused?(host, label: label))
      assert reused?(host, label: :a)
      refute reused?(host, label: :e)
      refute reused?(host, label: :b)
      assert reused?(host, label: :a)
    end

    test "none are kept when the setting is 0" do
      {:ok, module} = Modules.load(@module, Runtime.Port)
      host = OneHost.start(module.prepared, keep: 0)
      for _round <- 1..3, do: refute(reused?(host, label: :a))
    end

    test "not one that holds more than the call may take", %{host: host} do
      refute reused?(host, label: :a)
      refute reused?(host, label: :a, limits: %{free: 65_536})
    end
  end
end
