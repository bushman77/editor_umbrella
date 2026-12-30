defmodule Llm.LlamaProcessTest do
  use ExUnit.Case, async: true

  @opts [:binary, :exit_status, :use_stdio, :stderr_to_stdout]

  setup do
    dir = Path.join(System.tmp_dir!(), "llama_process_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{executable: Path.join(dir, "llama-server")}
  end

  # Only closes the port and sends no signal: that is all the kernel does for
  # us when the VM aborts.
  test "closing the port stops the server", %{executable: executable} do
    {port, os_pid} = start(executable, "echo ready\nexec sleep 300\n")

    Port.close(port)

    assert_exits(os_pid)
  end

  test "a server that ignores SIGTERM is killed", %{executable: executable} do
    {port, os_pid} = start(executable, "trap '' TERM\necho ready\nexec sleep 300\n")

    Port.close(port)

    assert_exits(os_pid)
  end

  test "the port's os_pid is the server itself", %{executable: executable} do
    {port, os_pid} = start(executable, "echo ready $$\nexec sleep 300\n", "ready ")

    assert_received {:server_output, output}
    assert output |> String.split() |> List.last() |> String.to_integer() == os_pid

    Port.close(port)
    assert_exits(os_pid)
  end

  test "the server's exit status and arguments pass through", %{executable: executable} do
    write(executable, ~S(printf '%s|' "$@") <> "\nexit 7\n")

    port = Llm.LlamaProcess.open(executable, ["--alias", "two words"], @opts)

    assert_receive {^port, {:data, "--alias|two words|"}}, 5_000
    assert_receive {^port, {:exit_status, 7}}, 5_000
  end

  test "a file that is not executable raises like Port.open/2", %{executable: executable} do
    File.write!(executable, "#!/bin/sh\n")

    error = assert_raise ErlangError, fn -> Llm.LlamaProcess.open(executable, [], @opts) end
    assert error.original == :eacces
  end

  defp start(executable, body, expected \\ "ready") do
    write(executable, body)
    port = Llm.LlamaProcess.open(executable, [], @opts)
    assert_receive {^port, {:data, output}}, 5_000
    assert output =~ expected
    send(self(), {:server_output, output})
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  defp write(executable, body) do
    File.write!(executable, "#!/bin/sh\n" <> body)
    File.chmod!(executable, 0o755)
  end

  # tail exits when the pid does, so its exit_status is the barrier.
  defp assert_exits(os_pid) do
    tail = System.find_executable("tail")

    watcher =
      Port.open({:spawn_executable, tail}, [
        :exit_status,
        args: ["--pid=#{os_pid}", "-f", "/dev/null"]
      ])

    assert_receive {^watcher, {:exit_status, 0}}, 15_000
  end
end
