defmodule Alternera.PluginWasmFramework.PortSendTest do
  @moduledoc """
  `Protocol.send_frame/3`: a host that stopped reading never holds the
  process that writes to it, a client's connection when its step runs inline.
  """
  use ExUnit.Case, async: true

  alias Alternera.PluginWasmFramework.Runtime.Port.Protocol

  setup do
    port = Port.open({:spawn_executable, "/bin/cat"}, [:binary, {:packet, 4}])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {_out, 0} = System.cmd("kill", ["-STOP", Integer.to_string(os_pid)])

    on_exit(fn ->
      System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end)

    %{port: port, os_pid: os_pid}
  end

  defp now, do: System.monotonic_time(:millisecond)

  test "gives up at the deadline, and sends once the host reads again", context do
    %{port: port, os_pid: os_pid} = context
    large = String.duplicate("x", 1_000_000)
    assert Protocol.send_frame(port, large, now() + 50) == :ok

    {us, result} = :timer.tc(fn -> Protocol.send_frame(port, "more", now() + 50) end)
    assert result == :timeout
    assert us in 40_000..1_000_000

    {_out, 0} = System.cmd("kill", ["-CONT", Integer.to_string(os_pid)])
    assert Protocol.send_frame(port, "more", now() + 5_000) == :ok
    assert_receive {^port, {:data, ^large}}, 5_000
    assert_receive {^port, {:data, "more"}}, 5_000
  end

  test "says so when the port is closed", %{port: port} do
    Port.close(port)
    assert Protocol.send_frame(port, "x", now() + 50) == :closed
  end
end
