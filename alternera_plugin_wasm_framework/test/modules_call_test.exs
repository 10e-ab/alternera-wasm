defmodule Alternera.PluginWasmFramework.ModulesCallTest do
  @moduledoc """
  `Modules.call/7`: a call whose module is gone runs once more on the one
  compiled again, within the time the call had from the start.
  """
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Runtime

  defmodule Gone do
    @moduledoc false
    # Finds out late, as a call that waited for a process first does.
    def call(wait_ms, _export, _input, _limits, host) do
      Process.sleep(wait_ms)
      {{:error, :module_gone}, %{}, host.state}
    end
  end

  defmodule Here do
    @moduledoc false
    def call(_prepared, _export, _input, limits, host),
      do: {{:ok, limits}, %{}, host.state}
  end

  @limits %{timeout_ms: 1_000, memory_bytes: 1_048_576, grace_ms: 7}

  defp call(again, opts \\ []),
    do:
      Modules.call(
        %{digest: "d", runtime: Gone, prepared: 60},
        again,
        "alternera_run",
        "",
        @limits,
        Runtime.no_host(),
        opts
      )

  test "the second run gets what the first try and the compile left" do
    again = fn ->
      Process.sleep(60)
      {:ok, %{digest: "d", runtime: Here, prepared: nil}}
    end

    assert {{:ok, %{timeout_ms: left, grace_ms: 7}}, _stats, nil} = call(again)
    assert left <= 880
    assert left > 0
  end

  test "a check's second run gets its whole time, however long the compile took" do
    again = fn ->
      Process.sleep(60)
      {:ok, %{digest: "d", runtime: Here, prepared: nil}}
    end

    assert {{:ok, %{timeout_ms: 1_000}}, _stats, nil} = call(again, full_time: true)
  end

  test "a module gone once more when it runs again is a trap, which a step can answer" do
    again = fn -> {:ok, %{digest: "d", runtime: Gone, prepared: 0}} end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {{:error, {:trap, message}}, _stats, nil} = call(again)
        assert message =~ "removed twice"
      end)

    assert log =~ "gone again"
  end

  test "a module that is not ready in time is the answer, as it is" do
    failure = {:error, :module_not_ready, "still being compiled"}
    assert {{:failure, ^failure}, _stats, nil} = call(fn -> {:failure, failure} end)
  end
end
