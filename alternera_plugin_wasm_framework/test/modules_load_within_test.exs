defmodule Alternera.PluginWasmFramework.ModulesLoadWithinTest do
  @moduledoc """
  `Modules.load_within/3`: a step waits for a module being compiled no
  longer than it may, and the compile goes on without it.
  """
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Modules

  defmodule SlowRuntime do
    @moduledoc false
    def prepare(wasm) do
      Process.sleep(300)
      {:ok, wasm}
    end
  end

  defmodule FailingRuntime do
    @moduledoc false
    def prepare(wasm) do
      "module " <> path = wasm
      :counters.add(:persistent_term.get({__MODULE__, path}), 1, 1)
      Process.sleep(50)
      {:error, "no room"}
    end
  end

  setup do
    path = Path.join(System.tmp_dir!(), "load-within-#{System.unique_integer([:positive])}.wasm")
    File.write!(path, "module #{path}")
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "gives up in time, leaves no message, and the next call finds it compiled", %{path: path} do
    {us, result} = :timer.tc(fn -> Modules.load_within(path, 20, SlowRuntime) end)
    assert result == :not_ready
    assert us < 250_000

    assert {:ok, %{runtime: SlowRuntime}} = Modules.load_within(path, 5_000, SlowRuntime)
    assert {:ok, %{runtime: SlowRuntime}} = Modules.load_within(path, 0, SlowRuntime)
    refute_receive _late, 50
    assert Process.info(self(), :monitors) == {:monitors, []}
  end

  test "steps that miss together share one compile, and a failure is not repeated at once",
       %{path: path} do
    compiles = :counters.new(1, [])
    :persistent_term.put({FailingRuntime, path}, compiles)
    on_exit(fn -> :persistent_term.erase({FailingRuntime, path}) end)

    1..50
    |> Task.async_stream(
      fn _n ->
        assert {:error, "no room"} = Modules.load_within(path, 5_000, FailingRuntime)
      end,
      max_concurrency: 50
    )
    |> Stream.run()

    assert {:error, "no room"} = Modules.load_within(path, 5_000, FailingRuntime)
    assert :counters.get(compiles, 1) == 1
  end

  test "answers why a module cannot be loaded" do
    assert {:error, "could not read the language module" <> _} =
             Modules.load_within("/nowhere/module.wasm", 1_000, SlowRuntime)
  end
end
