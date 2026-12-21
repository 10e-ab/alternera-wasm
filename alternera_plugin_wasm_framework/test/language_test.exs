defmodule Alternera.PluginWasmFramework.LanguageTest do
  @moduledoc """
  The language step over the test guest: what the kit's scenarios that
  need a program check, done with the guest's fixed behaviours (`env`
  hands back what the script is given, `host` makes one host call).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Provisional.Store
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.PluginWasmFramework.Language
  alias Alternera.PluginWasmFramework.MemoryLimit
  alias Alternera.PluginWasmFramework.TestLanguage
  alias Alternera.PluginWasmFramework.TestModuleLanguage

  @tenant "language-test"
  @got %{"in" => "vars", "name" => "got"}

  defp context(phase, overrides) do
    PluginTest.context(
      Map.merge(
        %{phase: phase, side: PluginTest.side_of(phase), tenant_id: @tenant, tenant_vars: %{}},
        overrides
      )
    )
  end

  defp run(settings, phase, message, overrides \\ %{}) do
    settings = Map.merge(%{"direction" => "request"}, settings)
    step = PluginTest.step!(TestLanguage, settings)
    PluginTest.run_step(step, phase, message, context(phase, overrides))
  end

  defp got({_kind, _message, %{writes: writes}}), do: got_in(writes)
  defp got({:ok, _body, _summary, %{writes: writes}}), do: got_in(writes)

  defp got_in(writes) do
    Enum.find_value(writes, fn
      {%{in: :vars, name: "got"}, value} -> value
      _other -> nil
    end)
  end

  describe "what the script is given" do
    test "the request's headers, query, facts, variables, inputs and steps" do
      head = %{
        method: "POST",
        path: "/orders/7",
        headers: [{"X-Kit", "from header"}, {"content-type", "text/plain"}],
        query_string: "kit=from%20query"
      }

      result =
        run(%{"source" => "env", "reads_body" => false, "target" => @got}, :request, head, %{
          view:
            Map.merge(PluginTest.context().view, %{
              vars: %{"kit" => "from var"},
              input: %{"kit" => "from input"}
            })
        })

      env = Jason.decode!(got(result))
      assert env["own"] == "req"
      assert env["mode"] == "value"
      assert env["req"]["headers"]["x-kit"] == "from header"
      assert env["req"]["content_type"] == "text/plain"
      assert env["req"]["query"] == %{"kit" => "from query"}
      assert env["req"]["method"] == "POST"
      assert env["req"]["path"] == "/orders/7"
      assert env["req"]["body_size"] == nil
      assert env["vars"] == %{"kit" => "from var"}
      assert env["input"] == %{"kit" => "from input"}
      assert env["res"] == nil
    end

    test "a body target is a string target; a held body has its size" do
      result = run(%{"source" => "env"}, :request_body, "twelve bytes")
      {:ok, _body, _summary, %{writes: [{%{in: :request_body}, json}]}} = result
      env = Jason.decode!(json)
      assert env["mode"] == "string"
      assert env["req"]["body_size"] == 12
    end

    test "a response step gets the response and its own body, not the request's" do
      result =
        run(%{"direction" => "response", "source" => "body response"}, :response_body, "resp")

      assert {:ok, "resp", _summary, %{writes: []}} = result

      assert {:error, :script_error, "line 1: no such body"} =
               run(%{"direction" => "response", "source" => "body request"}, :response_body, "r")
    end

    test "a body on disk is read in pieces through its handle" do
      dir = Path.join(System.tmp_dir!(), "alternera-wasm-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      path = Path.join(dir, "body")
      body = String.duplicate("0123456789", 1000)
      File.write!(path, body)
      on_exit(fn -> File.rm_rf(dir) end)

      result =
        run(%{"source" => "body request", "target" => @got}, :request_body, {:file, path, 10_000})

      assert got(result) == body
    end
  end

  describe "host calls" do
    test "store.put then store.get" do
      assert {:ok, _body, _summary, %{writes: [{_got, [true]}]}} =
               run(
                 %{"source" => ~s(host store.put ["kit","k","stored"]), "target" => @got},
                 :request_body,
                 "x"
               )

      result =
        run(%{"source" => ~s(host store.get ["kit","k"]), "target" => @got}, :request_body, "x")

      assert got(result) == ["stored"]
    end

    test "a store failure the script does not handle fails the step with its type" do
      result =
        run(%{"source" => ~s(host store.get [1,"k"])}, :request_body, "x")

      assert {:error, "store_invalid_value", "a store name is text, got 1"} = result
    end

    test "a handled failure is the script's answer" do
      result = run(%{"source" => ~s(hostcatch store.get [1,"k"])}, :request_body, "x")
      assert {:ok, _body, _summary, %{writes: [{_body_target, "caught"}]}} = result
    end

    test "a read from a secret store marks what the step wrote" do
      :ok = PluginTest.secret_store(@tenant, "kitsecret")
      :ok = Store.put(@tenant, "kitsecret", "k", "hidden-value", [])

      result =
        run(
          %{"source" => ~s(host store.get ["kitsecret","k"]), "target" => @got},
          :request_body,
          "x"
        )

      assert {:ok, _body, summary, %{writes: [{_got, ["hidden-value"]}]}} = result
      assert summary.secret_outputs
      assert Map.has_key?(summary.header_vars, "got")
    end

    test "tenant.var gives the value; tenant.secret its reference" do
      vars = %{tenant_vars: %{"kit_var" => "plain value"}}

      assert ["plain value"] ==
               got(
                 run(
                   %{"source" => ~s(host tenant.var ["kit_var"]), "target" => @got},
                   :request_body,
                   "x",
                   vars
                 )
               )

      assert ["{{secret.kit_secret}}"] ==
               got(
                 run(
                   %{"source" => ~s(host tenant.secret ["kit_secret"]), "target" => @got},
                   :request_body,
                   "x"
                 )
               )

      assert {:error, "unresolved_variable", _message} =
               run(%{"source" => ~s(host tenant.var ["missing"])}, :request_body, "x", vars)
    end

    test "pipeline.call runs in the step's process and hands back the result" do
      parent = self()

      call = fn target, state, time_left ->
        send(parent, {:called, self(), target, time_left})
        {{:ok, %{view: %{}, current: "callee body", result: "callee result"}}, state + 1}
      end

      result =
        run(
          %{"source" => ~s(host pipeline.call ["kit_callee",{"n":1}]), "target" => @got},
          :request_body,
          "x",
          %{call_pipeline: %{run: call, state: 0}}
        )

      assert_received {:called, ^parent, {"kit_callee", %{"n" => 1}}, time_left}
      assert time_left > 0
      assert {:ok, _body, _summary, extras} = result

      assert [["callee result", _exchange]] =
               Enum.map(extras.writes, &elem(&1, 1)) |> Enum.take(1)

      assert extras.calls_state == 1
    end

    test "a callee's false result reaches the script as false" do
      call = fn _target, state, _time_left ->
        {{:ok, %{view: %{}, current: "x", result: false}}, state}
      end

      result =
        run(
          %{"source" => ~s(host pipeline.call ["kit_callee"]), "target" => @got},
          :request_body,
          "x",
          %{call_pipeline: %{run: call, state: nil}}
        )

      assert [false, _exchange] = got(result)
    end

    test "a body file that cannot be read is no body to the script" do
      state =
        Alternera.PluginWasmFramework.HostCalls.new(
          bodies: %{request: {:file, "/nonexistent/alternera-body", 10}, response: nil}
        )

      assert {:none, _state} = Alternera.PluginWasmFramework.HostCalls.body(:request, 0, 4, state)
    end

    test "log lines past the cap are dropped" do
      assert {:skip, _reason} = run(%{"source" => "hostloop 80"}, :request_body, "x")
    end
  end

  describe "fail" do
    defp fail_with(source), do: run(%{"source" => source}, :request_body, "body")

    test "a valid type and status fail the step with them" do
      assert {:error, "kit_type", "went wrong", %{status: 418, on_purpose: true}} =
               fail_with("fail kit_type 418 went wrong")

      assert {:error, "kit_type", "no status", %{on_purpose: true} = extra} =
               fail_with("fail kit_type - no status")

      refute Map.has_key?(extra, :status)
    end

    test "a type that is not a slug is the script's error" do
      assert {:error, :script_error, message} = fail_with("fail Bad.Type - went wrong")
      assert message =~ "fail: the type must be"
      assert message =~ "Bad.Type"
    end

    test "a status outside 100 to 599, or not a whole number, is the script's error" do
      for status <- ~w(700 0 abc 4.5) do
        assert {:error, :script_error, message} = fail_with("fail kit #{status} went wrong")
        assert message =~ "fail: the status must be a whole number from 100 to 599"
        assert message =~ status
      end
    end
  end

  describe "the node's log" do
    test "a guest's error text is logged on one line, its control characters escaped" do
      log =
        capture_log(fn ->
          assert {:error, :script_error, _text} =
                   run(
                     %{"source" => "error 1 first\n12:00:00.000 [warning] forged\r\x01"},
                     :request_body,
                     "body"
                   )
        end)

      assert log =~ ~S(first\n12:00:00.000 [warning] forged\r\x01)
      refute log =~ "\n12:00:00.000 [warning] forged"
    end

    test "a guest's error text is cut to 1 KiB in the log" do
      long = String.duplicate("A", 60_000)

      log =
        capture_log(fn ->
          assert {:error, :script_error, _text} =
                   run(%{"source" => "error 1 " <> long}, :request_body, "body")
        end)

      assert log =~ String.duplicate("A", 1000) <> "…"
      refute log =~ String.duplicate("A", 1025)
    end
  end

  describe "limits" do
    test "the summary says the memory used of the limit" do
      {:ok, _body, summary, _extras} = run(%{"source" => "return y"}, :request_body, "x")
      assert summary.memory =~ ~r/^\d+ of 4 MiB$/
    end

    test "Body × gives a multiple of the body, never under the floor" do
      settings = %{"source" => "return y", "memory_limit" => %{"mode" => "body", "factor" => 8}}

      {:ok, _body, summary, _extras} =
        run(settings, :request_body, String.duplicate("a", 2_000_000))

      assert summary.memory =~ ~r/ of 16 MiB$/
      {:ok, _body, summary, _extras} = run(settings, :request_body, "x")
      assert summary.memory =~ ~r/ of 8 MiB$/
    end

    test "a memory failure names the setting that applied" do
      result =
        run(
          %{"source" => "grow", "memory_limit" => %{"mode" => "body", "factor" => 8}},
          :request_body,
          "x"
        )

      assert {:error, :memory_limit, message} = result
      assert message =~ "Body × 8, 8 MiB on this body"
      refute message =~ "pick Body ×"
    end

    test "a Flat memory failure points at Body ×" do
      assert {:error, :memory_limit, message} =
               run(%{"source" => "grow"}, :request_body, "x")

      assert message =~ "(Flat 4 MiB)"
      assert message =~ "or pick Body × so the limit grows with the body"
    end

    test "an endless loop ends within the step's time left" do
      started = System.monotonic_time(:millisecond)

      assert {:error, :timeout, _message} =
               run(%{"source" => "loop"}, :request_body, "x", %{time_left_ms: 1_000})

      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "a trap is a script error" do
      assert {:error, :script_error, "the script stopped: " <> _reason} =
               run(%{"source" => "trap"}, :request_body, "x")
    end
  end

  describe "settings" do
    test "a source over 64 KiB, unknown keys and a body limit without a body are refused" do
      assert {:error, [message]} =
               TestLanguage.init(%{
                 "direction" => "request",
                 "source" => String.duplicate("a", 70_000)
               })

      assert message =~ "at most 65536"

      assert {:error, ["colour is not a setting"]} =
               TestLanguage.init(%{"direction" => "request", "colour" => "red"})

      assert {:error, [message]} =
               TestLanguage.init(%{
                 "direction" => "request",
                 "reads_body" => false,
                 "memory_limit" => %{"mode" => "body"}
               })

      assert message =~ "memory_limit.mode body needs the step to hold its body"
    end

    test "a limit over the node's ceiling names it" do
      assert {:error, [message]} =
               TestLanguage.init(%{
                 "direction" => "request",
                 "memory_limit" => %{"mode" => "flat", "mib" => 4096}
               })

      assert message ==
               "memory_limit.mib must be a whole number from 1 to #{MemoryLimit.ceiling_mib()}"
    end

    test "the schema is one the SDK casts: patterns compile, defaults pass" do
      for lang <- [TestLanguage.language(), TestModuleLanguage.language()] do
        assert Settings.schema_problems(Language.settings_schema(lang)) == []
      end
    end

    test "errors/2 keys each refusal at its field, collecting the schema's" do
      assert [
               %SettingError{key: ["direction"], rule: :direction},
               %SettingError{key: ["reads_body"], rule: :type},
               %SettingError{key: ["memory_limit", "mode"], rule: :enum}
             ] =
               Language.errors(TestLanguage.language(), %{
                 "direction" => "sideways",
                 "reads_body" => "yes",
                 "memory_limit" => %{"mode" => "heap"}
               })

      assert [%SettingError{key: ["targets", 0, "to"], rule: :plugin}] =
               Language.errors(TestLanguage.language(), %{
                 "direction" => "answer",
                 "target" => %{"in" => "response_body", "path" => "a"}
               })

      assert Language.errors(TestLanguage.language(), %{"direction" => "answer"}) == []
    end

    test "a To row is named by its stored index, and a load refuses a bad row rather than dropping it" do
      bad_first = %{
        "direction" => "request",
        "targets" => [
          %{"output" => "nope", "to" => %{"in" => "vars", "name" => "a"}},
          %{"output" => "body", "to" => %{"in" => "request_body", "path" => "x"}}
        ]
      }

      assert [%SettingError{key: ["targets", 0]}] =
               Language.errors(TestLanguage.language(), bad_first)

      assert {:error, [_message]} = TestLanguage.load(bad_first)

      named_first = put_in(bad_first, ["targets", Access.at(0), "output"], "outputs")

      assert [%SettingError{key: ["targets", 1, "to"]}] =
               Language.errors(TestLanguage.language(), named_first)
    end

    test "a script writes a whole body, not a path in it" do
      assert {:error, [message]} =
               TestLanguage.init(%{
                 "direction" => "request",
                 "target" => %{"in" => "request_body", "path" => "a"}
               })

      assert message =~ "whole body"
    end

    test "a saved source is not compiled again when a pipeline loads" do
      assert {:ok, _opts, []} =
               TestLanguage.load(%{"direction" => "request", "source" => "x\n!bad"})

      assert {:error, _messages} =
               TestLanguage.init(%{"direction" => "request", "source" => "x\n!bad"})
    end

    test "a blank source does nothing" do
      assert {:skip, _reason} = run(%{"source" => "  "}, :request_body, "x")
    end

    test "describe counts lines" do
      assert Language.describe(TestLanguage.language(), %{
               "direction" => "response",
               "source" => "a\nb\n"
             }) == "Response: Test language, 2 lines"
    end

    test "the proxy cannot read calls or variables out of a source" do
      assert TestLanguage.pipelines_called(%{"source" => "x"}) == []
      assert TestLanguage.tenant_vars_unseen?(%{"source" => "x"})
      refute TestLanguage.tenant_vars_unseen?(%{})
    end
  end
end
