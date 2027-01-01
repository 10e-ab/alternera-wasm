defmodule Alternera.Plugins.JavascriptReuseTest do
  @moduledoc """
  An instance used again shows a call nothing of an earlier one
  (`alternera_reset`, `guest/javascript_guest.c`). Each case leaves something behind in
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

  @module Path.expand("../priv/javascript.wasm", __DIR__)
  @body ~s({"orderId":"ord-000123","secret":"of the call before"})
  @env %{steps: %{"a" => %{"secret" => "PREVIOUS"}}}

  @probe ~S"""
  const e=new Error("m"); let names=Object.getOwnPropertyNames(globalThis).sort().join();
  return [typeof kept, typeof locked, JSON.stringify(vars), JSON.stringify([1]), [1].map(x=>x).join(), String({}.kept), typeof [].filter, String(Math.max.kept), String((function*(){}).__proto__.kept), String([][Symbol.iterator]().__proto__.kept), [].length+String([][0]), String(Math.kept), Object.isFrozen(Math), String(store.kept), String(log.kept), typeof e.stack, e.stack, Error.stackTraceLimit, names.length].join("|")
  """

  # {what is left behind, the script, whether its instance is kept}
  @cases [
    {"global", ~S|kept = req.body.slice(0,30); return "a"|, false},
    {"globalThis",
     ~S|globalThis.kept="HIJACK"; Object.defineProperty(globalThis,"locked",{value:"HIJACK"}); return "a"|,
     false},
    {"accessor global",
     ~S|Object.defineProperty(globalThis,"vars",{get(){return "HIJACK"},set(v){},configurable:true}); return "a"|,
     false},
    {"replace builtin",
     ~S|JSON.stringify=()=>"HIJACK"; Array.prototype.map=()=>"HIJACK"; return "a"|, false},
    {"add to prototype", ~S|Object.prototype.kept="HIJACK"; return "a"|, false},
    {"remove builtin", ~S|delete Array.prototype.filter; return "a"|, false},
    {"nested",
     ~S|Math.max.kept="HIJACK"; (function*(){}).__proto__.kept="HIJACK"; [][Symbol.iterator]().__proto__.kept="HIJACK"; return "a"|,
     false},
    {"array prototype element", ~S|Array.prototype.push("HIJACK"); return "a"|, false},
    {"prototype chain", ~S|Object.setPrototypeOf(Math,{kept:"HIJACK"}); return "a"|, false},
    {"flag only", ~S|Object.defineProperty(JSON,"parse",{enumerable:true}); return "a"|, false},
    {"prototype of a prototype",
     ~S|Object.setPrototypeOf(Date.prototype,{kept:"HIJACK"}); return "a"|, false},
    {"breaks out of its function",
     ~S|return "a" }); let kept = "HIJACK"; (function () { return "a"|, false},
    {"finalization, in garbage cycles",
     ~S|const t={}; t.t=t; const r=new FinalizationRegistry(()=>{globalThis.kept="HIJACK"}); r.r=r; t.r=r; r.register(t, 1); return "a"|,
     true},
    {"class extends builtin", ~S|class A extends Array{}; new A().push(1); return "a"|, true},
    {"getter swapped",
     ~S|Object.defineProperty(RegExp.prototype,"flags",{get(){return "HIJACK"}}); return "a"|,
     false},
    {"freeze", ~S|Object.freeze(Math); return "a"|, false},
    {"api object", ~S|store.kept="HIJACK"; log.kept="HIJACK"; return "a"|, false},
    {"stack hook", ~S|Error.prepareStackTrace=()=>"HIJACK"; return "a"|, false},
    {"stack limit", ~S|Error.stackTraceLimit=0; return "a"|, false},
    {"promise job", ~S|Promise.resolve().then(()=>{globalThis.kept="HIJACK"}); return "a"|,
     false},
    {"finalization",
     ~S|globalThis.q=1; new FinalizationRegistry(()=>{globalThis.kept="HIJACK"}).register({},1); return "a"|,
     false},
    {"finalization, no global",
     ~S|new FinalizationRegistry(()=>{globalThis.kept="HIJACK"}).register({},1); return "a"|,
     true},
    {"weakmap on builtin", ~S|const w=new WeakMap(); w.set(Math,"HIJACK"); return "a"|, true},
    {"symbol registry", ~S|Symbol.for("HIJACK"); return "a"|, true},
    {"private field on builtin",
     ~S|class R{constructor(o){return o}}; class P extends R{#p="HIJACK"; constructor(o){super(o)} static r(o){return o.#p}}; new P(Math); return "a"|,
     false},
    {"throw", ~S|throw new Error("boom")|, true},
    {"callee, kept on own function",
     ~S|const f=arguments.callee; const before=f.kept; f.kept="HIJACK"; return String(before)|,
     true},
    {"reads the body", ~S|return JSON.parse(req.body).orderId|, true},
    {"own error, renamed",
     ~S|const e=new Error("x"); e.name="Mine"; e.toString=()=>"HIJACK"; throw e|, true},
    {"replaces its globals",
     ~S|req="HIJACK"; vars={a:1}; outputs={k:"HIJACK"}; store=null; console=null; return "a"|,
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
    assert {:timeout, true} = run(host, "while (true) {}", limits: %{timeout_ms: 50})
    assert {_reply, false} = run(host, "return 1")
  end

  # The interpreter has no time checks of its own: these are stopped in its
  # loop, in the runtime's memory copies, in a pattern and under a catch.
  test "whatever a script is doing at its deadline, the process serves on", %{host: host} do
    for source <- [
          ~S|const t = new Uint8Array(3000000); while (true) { t.copyWithin(0, 1000000); t.fill(7) }|,
          ~S|return /^(a+)+$/.test("a".repeat(40) + "b")|,
          ~S|while (true) { try { while (true) throw new Error("x") } catch (e) {} }|
        ],
        timeout_ms <- [20, 45] do
      assert {:timeout, _reused?} = run(host, source, limits: %{timeout_ms: timeout_ms})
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
             run(host, ~S|const t = []; for (;;) t.push([1, 2, 3])|, limits: limits)

    assert {_reply, false} = run(host, "return 1")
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
          OneHost.run(host, ~S|return req.body + " " + vars.v + " " + Math.random()|, opts)

        assert reused? == n > 1
        assert [body, var, random] = String.split(text, " ")
        assert {body, var} == {~s({"n":#{n}}), to_string(n)}
        random
      end

    assert length(Enum.uniq(texts)) == 50
  end

  test "an instance does not grow over many calls", %{host: host} do
    source =
      ~S|const t = JSON.parse(req.body); return JSON.stringify({lines: t.lines.map(l => ({i: l.id, n: l.name, t: l.tags}))})|

    body =
      Jason.encode!(%{lines: for(n <- 1..60, do: %{id: n, name: "line #{n}", tags: ["a", "b"]})})

    for n <- 1..3_000 do
      assert {{:returned, _value, _type, _outputs}, reused?} =
               OneHost.run(host, source, body: body, label: :step)

      # Kept until its last: one past 4 MiB would be thrown away.
      assert reused? == n > 1
    end
  end
end
