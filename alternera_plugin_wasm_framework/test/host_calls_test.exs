defmodule Alternera.PluginWasmFramework.HostCallsTest do
  @moduledoc """
  `HostCalls.call/3`'s own guards: the caps on a host call's operation and
  argument, the held-bytes claim on a large argument, and a log line kept
  to one line.

  Serial: it replaces the SDK's host (`:alternera_plugin_sdk, :host`), an
  application env every other test reads.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.PluginWasmFramework.ClaimingHost
  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.HostCalls

  setup do
    host = Application.get_env(:alternera_plugin_sdk, :host)
    Application.put_env(:alternera_plugin_sdk, :host, ClaimingHost)

    on_exit(fn ->
      if host,
        do: Application.put_env(:alternera_plugin_sdk, :host, host),
        else: Application.delete_env(:alternera_plugin_sdk, :host)
    end)

    %{state: HostCalls.new(context: %{phase: :request, step: 1, tenant_id: "t"})}
  end

  defp json_string(bytes), do: ~s([") <> String.duplicate("x", bytes) <> ~s("])

  test "an argument over the cap is refused unread", %{state: state} do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    arg = json_string(Frame.max_host_arg_bytes())

    assert {{:error, "argument_too_large", _message}, ^state} = HostCalls.call("log", arg, state)
    assert ClaimingHost.claims() == []
  end

  test "a large argument is claimed while it is served, and given back", %{state: state} do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    arg = json_string(200_000)

    capture_log(fn ->
      assert {{:ok, _answer}, _state} = HostCalls.call("log", arg, state)
    end)

    assert ClaimingHost.claims() == [byte_size(arg)]
    assert ClaimingHost.held() == 0
  end

  test "a large argument is given up on when the step's time is spent", %{state: state} do
    ClaimingHost.set_budget(1_024 * 1_048_576)
    state = %{state | deadline: System.monotonic_time(:millisecond) - 1}
    arg = json_string(3_000_000)

    assert {{:error, "timeout", _message}, _state} = HostCalls.call("log", arg, state)
    assert ClaimingHost.held() == 0
    # A small one needs no time of its own.
    assert {{:ok, _answer}, _state} = HostCalls.call("log", ~s(["x"]), state)
  end

  test "a large argument the budget has no room for fails the call", %{state: state} do
    ClaimingHost.set_budget(1_000)

    assert {{:error, "memory_limit", message}, _state} =
             HostCalls.call("log", json_string(200_000), state)

    assert message =~ "no room"
    assert ClaimingHost.held() == 0
  end

  test "a small argument is not claimed", %{state: state} do
    ClaimingHost.set_budget(0)

    capture_log(fn ->
      assert {{:ok, _answer}, _state} = HostCalls.call("log", ~s(["hi"]), state)
    end)

    assert ClaimingHost.claims() == []
  end

  test "a log line keeps to one line", %{state: state} do
    ClaimingHost.set_budget(0)

    log =
      capture_log(fn ->
        HostCalls.call("log", Jason.encode!(["first\nINFO forged line\r\nthird"]), state)
      end)

    assert log =~ ~S(first\nINFO forged line\r\nthird)
    refute log =~ "\nINFO forged line"
  end

  test "close/1 on the run's first state closes what later states opened", %{state: _state} do
    path = Path.join(System.tmp_dir!(), "host_calls_test_#{System.unique_integer([:positive])}")
    File.write!(path, "0123456789")
    on_exit(fn -> File.rm(path) end)

    first = HostCalls.new(bodies: %{request: {:file, path, 10}, response: nil})
    {"0123", later} = HostCalls.body(:request, 0, 4, first)
    [file] = Map.values(later.files)

    # A runtime that raised lost `later`: an `after` has only `first`.
    HostCalls.close(first)
    assert {:error, _closed} = :file.pread(file, 0, 1)
  end
end
