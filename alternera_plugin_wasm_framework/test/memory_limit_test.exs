defmodule Alternera.PluginWasmFramework.MemoryLimitTest do
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.MemoryLimit

  @mib 1_048_576

  test "the default is Flat 4 MiB" do
    assert MemoryLimit.schema_field(8).default == %{"mode" => "flat", "mib" => 4}
    assert MemoryLimit.parse(%{"mode" => "flat"}, true) == {:ok, {:flat, 4}}
    assert MemoryLimit.bytes({:flat, 4}, 0) == 4 * @mib
  end

  test "Body × starts at 8, never gives less than the floor nor more than the ceiling" do
    assert MemoryLimit.parse(%{"mode" => "body"}, true) == {:ok, {:body, 8}}
    assert MemoryLimit.parse(%{"mode" => "body"}, true, 12) == {:ok, {:body, 12}}
    assert MemoryLimit.parse(%{"mode" => "body", "factor" => 5}, true, 12) == {:ok, {:body, 5}}
    assert MemoryLimit.bytes({:body, 8}, 0) == 8 * @mib
    assert MemoryLimit.bytes({:body, 8}, 4 * @mib) == 32 * @mib
    assert MemoryLimit.bytes({:body, 8}, 100 * @mib) == MemoryLimit.ceiling_mib() * @mib
  end

  test "the field bounds the numbers by the ceiling; parse refuses the other mode's number" do
    field = MemoryLimit.schema_field(12)
    assert %{range: {1, ceiling}} = Enum.find(field.fields, &(&1.key == "mib"))
    assert ceiling == MemoryLimit.ceiling_mib()

    assert {:error, ["factor"], _} = MemoryLimit.parse(%{"mode" => "flat", "factor" => 3}, true)
    assert {:error, ["mib"], _} = MemoryLimit.parse(%{"mode" => "body", "mib" => 3}, true)
    assert {:error, ["mode"], message} = MemoryLimit.parse(%{"mode" => "body"}, false)
    assert message =~ "reads_body"
  end

  test "words for a failure and the summary" do
    assert MemoryLimit.describe({:body, 8}) == "Body × 8"
    assert MemoryLimit.usage(20 * @mib + 1, 32 * @mib) == "21 of 32 MiB"
    assert MemoryLimit.to_settings({:flat, 16}) == %{"mode" => "flat", "mib" => 16}
  end
end
