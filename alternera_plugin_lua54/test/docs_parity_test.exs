defmodule Alternera.Plugins.Lua54DocsParityTest do
  @moduledoc """
  The framework's table of the languages side by side
  (`alternera_plugin_wasm_framework/docs/languages.md`): every name in
  backquotes in the Lua 5.4 column exists in this guest, and every name in
  its "Not there yet" row does not.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Lua54

  @table Path.expand("../../alternera_plugin_wasm_framework/docs/languages.md", __DIR__)
  @external_resource @table
  @column 3

  # Words in backquotes that are values, error types, syntax, the caught
  # error or functions the script itself defines (`each`), not names the
  # guest holds; `res` and `err` are empty on the request step this runs.
  @not_names ~w(null nil undefined true false try catch res err script_error invalid_result
                if_absent each head tail)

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
      PluginTest.step!(Lua54, %{"direction" => "request", "source" => source(present, absent)})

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
    list = fn names -> "{" <> Enum.map_join(names, ", ", &inspect/1) <> "}" end

    """
    local function get(path)
      local v = _G
      for k in string.gmatch(path, "[^.]+") do
        if type(v) ~= "table" then return nil end
        v = v[k]
      end
      return v
    end
    local missing, there = arr(), arr()
    for _, p in ipairs(#{list.(present)}) do if get(p) == nil then missing[#missing + 1] = p end end
    for _, p in ipairs(#{list.(absent)}) do if get(p) ~= nil then there[#there + 1] = p end end
    return json.encode(obj("missing", missing, "there", there))
    """
  end
end
