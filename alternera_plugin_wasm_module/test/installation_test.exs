defmodule Alternera.Plugins.WasmModuleInstallationTest do
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Installation
  alias Alternera.Plugins.WasmModule

  test "the upload guards are well formed installation settings" do
    assert Alternera.Plugin.Test.installation_problems(WasmModule) == []

    assert {:ok, env} =
             Installation.check(WasmModule.installation_schema(), %{
               "uploads_enabled" => false,
               "max_module_bytes" => 1_048_576
             })

    assert env[:uploads_enabled] == false
    assert env[:max_module_bytes] == 1_048_576
  end
end
