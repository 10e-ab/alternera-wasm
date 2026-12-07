defmodule Alternera.PluginWasmFramework.WasmexClaimsTest do
  @moduledoc """
  `Runtime.Wasmex` cannot see its guest grow, so a call with `claim: true`
  claims its memory limit past the free floor before it starts, gives it
  back when it ends, and ends as a refused claim when the budget has no
  room.

  Serial: it replaces the SDK's host (`:alternera_plugin_sdk, :host`), an
  application env every other test reads.
  """
  use ExUnit.Case, async: false

  alias Alternera.PluginWasmFramework.ClaimingHost
  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.Runtime.Port
  alias Alternera.PluginWasmFramework.Runtime.Wasmex
  alias Alternera.PluginWasmFramework.Slots

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)
  @mib 1_048_576

  setup do
    host = Application.get_env(:alternera_plugin_sdk, :host)
    Application.put_env(:alternera_plugin_sdk, :host, ClaimingHost)

    on_exit(fn ->
      if host,
        do: Application.put_env(:alternera_plugin_sdk, :host, host),
        else: Application.delete_env(:alternera_plugin_sdk, :host)
    end)

    {:ok, module} = Modules.load(@wasm_path, Wasmex)
    %{prepared: module.prepared}
  end

  defp call(prepared, claim?) do
    {:ok, frame} = Frame.request("return hi", %{})
    limits = %{timeout_ms: 5_000, memory_bytes: 32 * @mib, claim: claim?}
    Wasmex.call(prepared, "alternera_run", frame, limits, Runtime.no_host())
  end

  test "the limit past the free floor is claimed and given back", %{prepared: prepared} do
    ClaimingHost.set_budget(1_024 * @mib)
    assert {{:ok, _reply}, _stats, nil} = call(prepared, true)
    assert ClaimingHost.claims() == [32 * @mib - Port.free_bytes()]
    assert ClaimingHost.held() == 0
  end

  test "a call waiting for a slot holds no claim", %{prepared: prepared} do
    ClaimingHost.set_budget(1_024 * @mib)
    deadline = System.monotonic_time(:millisecond) + 5_000

    holders =
      for n <- 1..Slots.limit() do
        holder = spawn(fn -> Process.sleep(:infinity) end)
        {:ok, _slot} = Slots.acquire(holder, "holder-#{n}", deadline)
        holder
      end

    on_exit(fn -> Enum.each(holders, &Process.exit(&1, :kill)) end)

    {:ok, frame} = Frame.request("return hi", %{})
    limits = %{timeout_ms: 300, memory_bytes: 32 * @mib, claim: true}

    assert {:timeout, _stats, nil} =
             Wasmex.call(prepared, "alternera_run", frame, limits, Runtime.no_host())

    assert ClaimingHost.claims() == []
  end

  test "a refused claim ends the call as one", %{prepared: prepared} do
    ClaimingHost.set_budget(@mib)
    assert {{:error, {:claim_refused, :busy, _message}}, _stats, nil} = call(prepared, true)
    assert ClaimingHost.held() == 0
  end

  test "a call without claim claims nothing", %{prepared: prepared} do
    ClaimingHost.set_budget(0)
    assert {{:ok, _reply}, _stats, nil} = call(prepared, false)
    assert ClaimingHost.claims() == []
  end
end
