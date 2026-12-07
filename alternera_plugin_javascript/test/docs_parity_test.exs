defmodule Alternera.Plugins.JavascriptDocsParityTest do
  @moduledoc """
  The framework's table of the languages side by side
  (`alternera_plugin_wasm_framework/docs/languages.md`): every name in
  backquotes in the JavaScript column exists in this guest, and every name in
  its "Not there yet" row does not.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Javascript

  @table Path.expand("../../alternera_plugin_wasm_framework/docs/languages.md", __DIR__)
  @external_resource @table
  @column 2

  # Words in backquotes that are values, error types, syntax or the
  # caught error, not names the guest holds; `res` and `err` are empty on
  # the request step this runs.
  @not_names ~w(null nil undefined true false try catch res err script_error invalid_result if_absent)

  defp names(row) do
    ~r/`([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)`/
    |> Regex.scan(row, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 in @not_names or String.starts_with?(&1, "e.")))
  end

  defp rows do
    for "| " <> _ = line <- File.read!(@table) |> String.split("\n"),
        [what | columns] =
          line |> String.trim("|") |> String.split(" | ") |> Enum.map(&String.trim/1),
        what not in ["What", "---"],
        do: {what, Enum.at(columns, @column - 2)}
  end

  test "the table names what the guest has, and not what it lacks" do
    {missing, present} = Enum.split_with(rows(), fn {what, _cell} -> what == "Not there yet" end)
    absent = Enum.flat_map(missing, fn {_what, cell} -> names(cell) end)
    present = present |> Enum.flat_map(fn {_what, cell} -> names(cell) end) |> Enum.uniq()
    assert length(present) > 20 and absent != []

    step =
      PluginTest.step!(Javascript, %{
        "direction" => "request",
        "source" => source(present, absent)
      })

    context =
      PluginTest.context(%{
        phase: :request_body,
        side: :request,
        tenant_id: "parity",
        tenant_vars: %{}
      })

    result = PluginTest.run_step(step, :request_body, "kit body", context)
    assert {:ok, _body, _summary, %{writes: [{_where, json}]}} = result
    assert Jason.decode!(json) == %{"missing" => [], "there" => []}
  end

  defp source(present, absent) do
    """
    function get(path) {
      let v = globalThis
      for (const k of path.split(".")) {
        if (v === null || (typeof v !== "object" && typeof v !== "function")) return undefined
        v = v[k]
      }
      return v
    }
    return JSON.stringify({
      missing: #{Jason.encode!(present)}.filter(p => get(p) === undefined),
      there: #{Jason.encode!(absent)}.filter(p => get(p) !== undefined)
    })
    """
  end
end
