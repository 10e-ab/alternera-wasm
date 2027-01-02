defmodule Alternera.PluginWasmFramework.FrameTest do
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Frame

  defp field(bytes), do: [<<byte_size(bytes)::little-32>>, bytes]

  defp reply(status, flags, a, b, c, outputs),
    do: IO.iodata_to_binary([status, flags, field(a), field(b), field(c), field(outputs)])

  test "a request frame is the source's length, the source and the env as JSON" do
    {:ok, frame} = Frame.request("return 1", %{"a" => 1})
    assert <<8::little-32, "return 1", json::binary>> = IO.iodata_to_binary(frame)
    assert Jason.decode!(json) == %{"a" => 1}
  end

  test "replies decode by their status" do
    assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply(0, 0, "hi", "", "", ""))

    assert {:returned, {:json, [1]}, "application/json", %{}} =
             Frame.decode_reply(reply(0, 3, "[1]", "application/json", "", ""))

    assert {:nothing, %{"a" => 1}} = Frame.decode_reply(reply(1, 0, "", "", "", ~s({"a":1})))
    assert :allocation_refused = Frame.decode_reply(<<4>>)
    assert {:error, _why} = Frame.decode_reply(<<0, 0, 9::little-32, "short">>)
  end

  test "a batch's frame is its fields, its flags and the text" do
    batch = %{
      source: "s",
      env: "{}",
      log: nil,
      head: "",
      tail: "",
      stats: "",
      phase: :each,
      started?: true,
      text: ["[1", ",2"]
    }

    assert IO.iodata_to_binary(Frame.batch_request(batch)) ==
             <<1::little-32, "s", 2::little-32, "{}", 0::128, 1, 1, 0, "[1,2">>

    # An empty log is one to read back all the same: the setup read nothing.
    frame = Frame.batch_request(%{batch | log: "", phase: :tail, started?: false, text: ""})
    assert <<_fields::binary-size(27), 2, 0, 1>> = IO.iodata_to_binary(frame)
  end

  test "a batch's reply, or the script's failure" do
    counts = <<9::little-32, 3::little-32, 1::little-32>>

    assert Frame.decode_batch(reply(7, 1, "1,2", "log", counts, "")) ==
             {:batch,
              %{
                output: "1,2",
                log: "log",
                read: 9,
                records: 3,
                dropped: 1,
                closed?: true,
                problem: nil
              }}

    assert {:batch, %{problem: :array}} = Frame.decode_batch(reply(7, 3, "", "", counts, ""))
    assert {:batch, %{problem: :element}} = Frame.decode_batch(reply(7, 4, "", "", counts, ""))
    assert {:error, _why} = Frame.decode_batch(reply(7, 0, "", "", "", ""))
    assert {:nothing, %{}} = Frame.decode_batch(reply(1, 0, "", "", "", ""))
  end

  test "a check answers its problems with their lines" do
    assert :ok = Frame.decode_check("[]")
    assert {:error, [{2, "bad"}]} = Frame.decode_check(~s([{"line":2,"message":"bad"}]))
  end
end
