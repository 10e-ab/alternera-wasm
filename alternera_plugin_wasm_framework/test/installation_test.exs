defmodule Alternera.PluginWasmFramework.InstallationTest do
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Installation
  alias Alternera.PluginWasmFramework.Installation, as: Schema

  test "the schema is well formed and named by the application env" do
    assert Installation.schema_problems(Schema.installation_schema()) == []
    assert Application.get_env(:alternera_plugin_wasm_framework, :installation_schema) == Schema
  end

  test "a section casts to the env the framework reads" do
    assert {:ok, env} =
             Installation.check(Schema.installation_schema(), %{
               "runtime" => "port",
               "port_max" => 4,
               "cache_dir" => "/var/cache/wasm"
             })

    assert env[:runtime] == :port
    assert env[:port_max] == 4
    assert env[:cache_dir] == "/var/cache/wasm"
  end

  test "every wrong key is reported with its path" do
    assert {:error, errors} =
             Installation.check(Schema.installation_schema(), %{
               "runtime" => "jvm",
               "port_max" => "many"
             })

    assert errors |> Enum.map(& &1.path) |> Enum.sort() == [["port_max"], ["runtime"]]
  end

  # A key a module reads that the schema lacks could not be set from the
  # installation's file: the file's section is refused for it.
  test "every key the framework reads is in the schema" do
    read =
      Path.wildcard(Path.expand("../lib/**/*.ex", __DIR__))
      |> Enum.flat_map(fn path ->
        text = File.read!(path)

        Regex.scan(~r/get_env\((?::alternera_plugin_wasm_framework|@app), :([a-z_]+)/, text,
          capture: :all_but_first
        ) ++ Regex.scan(~r/\bsetting\(:([a-z_]+)/, text, capture: :all_but_first)
      end)
      |> List.flatten()
      # The installation schema's own name, and what Runtime records of its choice.
      |> Kernel.--(["installation_schema", "resolved_runtime"])
      |> MapSet.new()

    keys = Schema.installation_schema() |> Enum.map(& &1.key) |> MapSet.new()

    assert MapSet.size(read) > 10
    assert MapSet.difference(read, keys) == MapSet.new()
  end
end
