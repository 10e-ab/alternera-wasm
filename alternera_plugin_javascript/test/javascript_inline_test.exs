defmodule Alternera.Plugins.JavascriptInlineTest do
  @moduledoc """
  The JavaScript step keeps the promise of `inline: true`
  (`PluginWasmFramework.Language.inline?/1`): it ends in time and leaves the
  process that ran it, a client's connection, as it was.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Javascript
  alias Alternera.PluginWasmFramework.Runtime

  @on_port Runtime.impl() == Runtime.Port

  defp step(source, more \\ %{}),
    do:
      PluginTest.step!(
        Javascript,
        Map.merge(%{"direction" => "request", "source" => source}, more)
      )

  defp run(step, more \\ %{}) do
    context = PluginTest.context(Map.merge(%{phase: :request_body, side: :request}, more))
    PluginTest.run_step(step, :request_body, "{}", context)
  end

  defp promised?(source), do: Plugin.inline?(Javascript, step(source).opts)

  test "promises it for a script that names no pipeline and lists no store, on the port runtime" do
    assert promised?(~S|return req.body|) == @on_port
    refute promised?(~S|return pipeline.call("x")|)
    refute promised?(~S|return store.list("s")|)
    assert promised?(~S|return store.get("s", "k")|) == @on_port
  end

  test "a script that builds the name as it runs reaches no pipeline" do
    test = self()

    run = fn target, state, _left ->
      send(test, {:called, target})
      {{:error, "unexpected", "called"}, state}
    end

    result =
      run(step(~S|return globalThis["pipe" + "line"].call("x")|), %{
        call_pipeline: %{run: run, state: nil}
      })

    assert elem(result, 0) == :error
    assert inspect(result) =~ "pipeline.call is not available in this step"
    refute_received {:called, _target}
  end

  test "leaves no message, link or monitor, whether it ends or is stopped" do
    held = fn -> for key <- [:links, :monitors, :messages], do: Process.info(self(), key) end
    before = held.()
    run(step(~S|return req.body|))
    assert held.() == before

    {us, result} =
      :timer.tc(fn -> run(step("while (true) {}"), %{time_left_ms: 500}) end)

    assert elem(result, 0) == :error
    assert us < 500_000
    assert held.() == before
  end

  test "a large answer is read, and given up on when the step's time is spent" do
    large =
      step(~S|return "x".repeat(8 * 1024 * 1024)|, %{
        "memory_limit" => %{"mode" => "flat", "mib" => 64}
      })

    assert {:ok, _unchanged, _summary, %{values: %{"body" => body}}} = run(large)
    assert byte_size(body) == 8 * 1024 * 1024

    {us, _result} = :timer.tc(fn -> run(large, %{time_left_ms: 60}) end)
    assert us < 200_000
  end
end
