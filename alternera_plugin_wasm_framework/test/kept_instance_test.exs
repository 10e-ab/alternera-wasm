defmodule Alternera.PluginWasmFramework.KeptInstanceTest do
  @moduledoc """
  Which calls an instance is kept for, and what a guest can do while it
  resets: the host has answered by then, and the process may already serve
  another tenant. The test guest promises nothing except after its `keep`
  command. What a language leaves for the next call is tested with each
  (`lua54_reuse_test.exs`, `javascript_reuse_test.exs`).
  """
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Test.OneHost

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built: #{elem(Binary.available(), 1)}"
  end

  @module Path.expand("fixtures/test_guest.wasm", __DIR__)

  setup do
    {:ok, module} = Modules.load(@module, Runtime.Port)
    %{module: module.prepared}
  end

  defp keep(host, what, opts \\ []) do
    {{:returned, {:raw, last_reset}, nil, %{}}, reused?} =
      OneHost.run(host, "keep " <> what, [label: :step] ++ opts)

    {last_reset, reused?}
  end

  test "a guest that does not promise gets a fresh instance for every call", %{module: module} do
    host = OneHost.start(module)

    for _round <- 1..3 do
      assert {{:returned, {:raw, "fresh"}, nil, %{}}, false} =
               OneHost.run(host, "global", label: :step)
    end
  end

  test "an uploaded module's reset is never run", %{module: module} do
    host = OneHost.start(module, pinned: false)
    for _round <- 1..3, do: assert({"none", false} = keep(host, "nothing"))
  end

  test "a reset reaches neither the host nor a body", %{module: module} do
    test = self()

    answer = fn op, _arg ->
      send(test, {:asked, op})
      "[]"
    end

    for what <- ["host", "body"] do
      host = OneHost.start(module)
      assert {"none", false} = keep(host, what, answer: answer)
      assert {"refused", true} = keep(host, what, answer: answer, body: "the next call's")
    end

    refute_received {:asked, _op}
  end

  test "nor does it ask for memory past the call's free bytes", %{module: module} do
    host = OneHost.start(module)
    assert {"none", false} = keep(host, "grow", limits: %{free: 1_048_576})
    # Asking would have sent a frame this next call took for its own.
    assert {"refused", true} = keep(host, "nothing", limits: %{free: 1_048_576})
  end

  test "an instance past half of the call's limit is not used again", %{module: module} do
    host = OneHost.start(module)
    small = %{memory_bytes: 3 * 65_536}
    assert {"none", false} = keep(host, "nothing")
    assert {"refused", true} = keep(host, "nothing")
    # Kept after a call with room, and not taken by one without; then not kept.
    assert {"none", false} = keep(host, "nothing", limits: small)
    assert {"none", false} = keep(host, "nothing", limits: small)
  end
end
