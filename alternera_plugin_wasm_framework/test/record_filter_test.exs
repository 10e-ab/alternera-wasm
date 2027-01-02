defmodule Alternera.PluginWasmFramework.RecordFilterTest do
  @moduledoc """
  A Stream step's filter over the test guest: how the body becomes batches,
  and what is left behind when one fails, its process dies or the stream
  ends early. What a script sees is tested in the language's package.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.PluginWasmFramework.Language
  alias Alternera.PluginWasmFramework.RecordFilter
  alias Alternera.PluginWasmFramework.Runtime
  alias Alternera.PluginWasmFramework.StreamReader
  alias Alternera.PluginWasmFramework.TestLanguage

  defp language do
    %{
      TestLanguage.language()
      | stream: %{reader: &StreamReader.read/1, starter: %{request: "each $", response: "each $"}}
    }
  end

  defp filter(source, more \\ %{}, mib \\ 48) do
    {:ok, opts, []} =
      Language.load_step(language(), %{
        "direction" => "request",
        "source" => source,
        "mode" => "stream",
        "memory_limit" => %{"mode" => "flat", "mib" => mib}
      })

    context =
      PluginTest.context(
        Map.merge(%{phase: :request_body, side: :request, tenant_id: "record-filter"}, more)
      )

    {:ok, state} = RecordFilter.new(language(), opts, context, "{}")
    state
  end

  defp run(state, pieces) do
    {out, state} =
      Enum.reduce(pieces, {[], state}, fn piece, {out, state} ->
        {:ok, more, state} = RecordFilter.chunk(piece, state)
        {[out, more], state}
      end)

    {:ok, last, summary} = RecordFilter.finish(state)
    {IO.iodata_to_binary([out, last]), summary}
  end

  test "the array, head and tail go through the guest and are put together" do
    assert {"[1,2,3]", %{records: 3, dropped: 0, memory: memory}} =
             run(filter("each $"), [" [1", ",2, ", "3]", " "])

    assert memory =~ "of 48 MiB"

    assert {~s({"a":1,"rows":[1],"dropped":0,"records":1}), _summary} =
             run(filter("each $.rows head tail"), [~s({"a":1,"rows":[1],"b":2})])
  end

  test "an element larger than a piece is read again only when its text has doubled" do
    piece = String.duplicate("x,", 10_000)
    {:ok, _out, state} = RecordFilter.chunk("[\"", filter("each $"))

    {waits, _state} =
      Enum.map_reduce(1..100, state, fn _nth, state ->
        {:ok, out, state} = RecordFilter.chunk(piece, state)
        assert IO.iodata_length(out) == 0
        {state.wait, state}
      end)

    # 2 MB in 100 pieces: a few waits below 64 KiB, then one a doubling.
    assert length(Enum.uniq(waits)) in 6..9
  end

  test "an element cut short holds up no whole one behind it" do
    {:ok, _out, state} = RecordFilter.chunk(~s([{"id":1,"text":"hello world"), filter("each $"))
    {:ok, out, state} = RecordFilter.chunk("},", state)
    assert IO.iodata_to_binary(out) == ~s({"id":1,"text":"hello world"})
    {:ok, out, _state} = RecordFilter.chunk(~s({"id":2},), state)
    assert IO.iodata_to_binary(out) == ~s(,{"id":2})
  end

  test "a piece that can end no element waits, without a call of the guest" do
    {:ok, _out, state} = RecordFilter.chunk("[", filter("each $"))

    # Each batch replaces the text by what it left of it, in one piece.
    state =
      for <<byte <- ~s("a long string in tiny pieces")>>, reduce: state do
        state ->
          {:ok, out, state} = RecordFilter.chunk(<<byte>>, state)
          assert {IO.iodata_length(out), state.ends?, state.memory} == {0, false, {0, 1}}
          state
      end

    assert {:ok, out, state} = RecordFilter.chunk("]", state)
    assert IO.iodata_to_binary(out) == ~s("a long string in tiny pieces")
    assert {:ok, _last, %{records: 1}} = RecordFilter.finish(state)
  end

  test "a long element of commas in tiny pieces takes few calls" do
    {:ok, _out, state} = RecordFilter.chunk("[\"", filter("each $"))

    {misses, state} =
      Enum.map_reduce(1..20_000, state, fn _nth, state ->
        {:ok, _out, state} = RecordFilter.chunk(",", state)
        {state.misses, state}
      end)

    assert Enum.max(misses) in 10..16
    assert {:ok, out, _state} = RecordFilter.chunk("\"]", %{state | wait: 0})
    assert IO.iodata_length(out) == 20_002
  end

  test "keys after the array over the limit are named as what they are" do
    {:ok, _out, state} = RecordFilter.chunk(~s({"rows":[1]), filter("each $.rows tail"))

    assert {:error, :malformed_body, message} =
             RecordFilter.chunk(",\"x\":\"" <> String.duplicate("x", 16_777_216), state)

    assert message =~ "keys_after_too_large"
  end

  test "whether a large element passes does not depend on how the body is cut" do
    # Over half of what an element may be, with more than the rest behind it.
    body =
      ~s(["#{String.duplicate("x", 11_000_000)}",) <>
        String.duplicate(~s("y",), 2_000_000) <> "1]"

    for size <- [9_000, 40_000, 65_536] do
      pieces = for <<piece::binary-size(^size) <- body>>, do: piece
      last = binary_part(body, length(pieces) * size, rem(byte_size(body), size))

      assert {out, %{records: 2_000_002}} =
               run(filter("each $", %{time_left_ms: 30_000}, 120), pieces ++ [last])

      assert out == body
    end
  end

  test "a piece of any size goes in by 64 KiB at most" do
    numbers = Enum.map_join(1..100_000, ",", &Integer.to_string/1)
    {out, %{records: 100_000}} = run(filter("each $"), ["[" <> numbers <> "]"])
    assert out == "[" <> numbers <> "]"
  end

  test "the state shows nothing of the body, the env or the log when inspected" do
    {:ok, _out, state} = RecordFilter.chunk(~s(["hidden-element), filter("each $"))
    state = %{state | env: "hidden-env", log: "hidden-log", head: "hidden-head"}
    refute inspect(state) =~ "hidden"
  end

  test "a guest that traps fails the step" do
    capture_log(fn ->
      assert {:error, :script_error, _message} =
               RecordFilter.chunk("[1]", filter("eachtrap $"))
    end)
  end

  test "a whole stream has the tenant's read timeout" do
    state = filter("each $")
    past = %{state | deadline: System.monotonic_time(:millisecond) - 1}
    assert {:error, :timeout, message} = RecordFilter.chunk("[1]", past)
    assert message =~ "read timeout"
  end

  if Runtime.impl() == Runtime.Port do
    alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
    alias Alternera.PluginWasmFramework.Runtime.Port.Pool

    defp in_batch(source) do
      test = self()
      state = filter(source, %{time_left_ms: 20_000})
      pid = spawn(fn -> send(test, {:outcome, RecordFilter.chunk("[1,2]", state)}) end)
      port = eventually(fn -> with [{port, _depth, _state} | _] <- Pool.rows(pid), do: port end)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      # Into the guest.
      Process.sleep(50)
      {pid, port, os_pid}
    end

    defp eventually(check, left \\ 300) do
      case check.() do
        found when found not in [nil, false, []] -> found
        _not_yet when left > 0 -> Process.sleep(10) && eventually(check, left - 1)
        _not_yet -> flunk("still not so after three seconds")
      end
    end

    test "a helper that dies in a batch fails the step at once, and the next stream runs" do
      capture_log(fn ->
        {_pid, _port, os_pid} = in_batch("eachspin $")
        Compiler.kill(os_pid)
        assert_receive {:outcome, {:error, :script_error, message}}, 3_000
        assert message =~ "stopped unexpectedly"
      end)

      assert {"[1]", _summary} = run(filter("each $"), ["[1]"])
    end

    test "a helper that dies between two batches is not missed" do
      {:ok, out, state} = RecordFilter.chunk("[1,", filter("each $"))
      # Nothing is held for the stream: no helper is its own.
      assert Pool.rows(self()) == []
      {:ok, more, _state} = RecordFilter.chunk("2,", state)
      assert IO.iodata_to_binary([out, more]) == "[1,2"
    end

    test "a stream whose process dies in a batch, as when the client goes, leaves no helper busy" do
      {pid, port, _os_pid} = in_batch("eachspin $")
      watch = Port.monitor(port)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^watch, :port, ^port, _reason}, 3_000
      assert eventually(fn -> Pool.rows(pid) == [] end)
    end
  end
end
