defmodule Alternera.PluginWasmFramework.LanguageClaimsTest do
  @moduledoc """
  The language step claims a large reply from its guest against the
  held-bytes budget while it decodes it: the guest's growth claims went
  back when the call ended, and the reply is a copy in the node.

  Serial: it replaces the SDK's host (`:alternera_plugin_sdk, :host`), an
  application env every other test reads.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.PluginWasmFramework.ClaimingHost
  alias Alternera.PluginWasmFramework.Language
  alias Alternera.PluginWasmFramework.RecordFilter
  alias Alternera.PluginWasmFramework.StreamReader
  alias Alternera.PluginWasmFramework.TestLanguage

  setup do
    host = Application.get_env(:alternera_plugin_sdk, :host)
    Application.put_env(:alternera_plugin_sdk, :host, ClaimingHost)

    on_exit(fn ->
      if host,
        do: Application.put_env(:alternera_plugin_sdk, :host, host),
        else: Application.delete_env(:alternera_plugin_sdk, :host)
    end)

    :ok
  end

  # `env` answers the env it was given: a large variable makes a large
  # request frame and a large reply.
  defp run do
    settings = %{
      "direction" => "request",
      "source" => "env",
      "reads_body" => false,
      "target" => %{"in" => "vars", "name" => "got"}
    }

    step = PluginTest.step!(TestLanguage, settings)
    big = String.duplicate("x", 300_000)

    context =
      PluginTest.context(%{
        phase: :request,
        side: :request,
        tenant_id: "claims",
        view: Map.put(PluginTest.context().view, :vars, %{"big" => big})
      })

    PluginTest.run_step(step, :request, %{method: "GET", path: "/", headers: []}, context)
  end

  test "a large reply is claimed while it is decoded, and given back" do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    assert {:cont, _message, _extra} = run()
    # The request frame (it carries the variable), then the reply.
    assert [frame, reply] = ClaimingHost.claims()
    assert frame > 300_000 and reply > 300_000
    assert ClaimingHost.held() == 0
  end

  test "a large reply the budget has no room for fails the step as a refused claim" do
    # Room for the request frame, not for the reply beside it.
    ClaimingHost.set_budget(450_000)

    capture_log(fn ->
      assert {:error, "memory_limit", message, _extra} = run()
      assert message =~ "no room"
    end)

    assert ClaimingHost.held() == 0
  end

  test "a stream claims each batch while it runs and holds nothing between two" do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    state = stream_filter()
    {:ok, _out, state} = RecordFilter.chunk("[1,", state)
    assert ClaimingHost.held() == 0
    assert [first] = ClaimingHost.claims()
    {:ok, _out, state} = RecordFilter.chunk("2,", state)
    assert [^first, second] = ClaimingHost.claims()
    assert first < 200 and second < 200
    # A stream that ends early has nothing to give back.
    assert function_exported?(RecordFilter, :abort, 2) == false
    assert ClaimingHost.held() == 0
    assert state.records == 2
  end

  test "a batch the budget has no room for fails the stream" do
    ClaimingHost.set_budget(10)

    capture_log(fn ->
      assert {:error, _type, message} = RecordFilter.chunk("[1]", stream_filter())
      assert message =~ "no room"
    end)
  end

  defp stream_filter do
    starter = %{request: "each $", response: "each $"}
    lang = %{TestLanguage.language() | stream: %{reader: &StreamReader.read/1, starter: starter}}

    {:ok, opts, []} =
      Language.load_step(lang, %{
        "direction" => "request",
        "source" => "each $",
        "mode" => "stream"
      })

    context = PluginTest.context(%{phase: :request_body, side: :request, tenant_id: "claims"})
    {:ok, state} = RecordFilter.new(lang, opts, context, "{}")
    state
  end

  test "what a claim waited comes out of the guest's time" do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    ClaimingHost.set_wait(500)

    settings = %{"direction" => "request", "source" => "loop", "reads_body" => false}
    step = PluginTest.step!(TestLanguage, settings)
    context = PluginTest.context(%{phase: :request, side: :request, time_left_ms: 1_000})
    message = %{method: "GET", path: "/", headers: []}

    capture_log(fn ->
      {us, result} = :timer.tc(fn -> PluginTest.run_step(step, :request, message, context) end)
      assert elem(result, 1) in ["timeout", :timeout]
      assert us < 1_000_000
    end)

    assert ClaimingHost.held() == 0
  end
end
