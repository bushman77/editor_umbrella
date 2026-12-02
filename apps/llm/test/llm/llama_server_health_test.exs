defmodule Llm.LlamaServerHealthTest do
  # Not async: points the :llm host and port at a fake server.
  use ExUnit.Case, async: false

  alias Llm.LlamaServer

  setup do
    saved = Map.new([:host, :port], &{&1, Application.fetch_env(:llm, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    :ok
  end

  # A one-endpoint HTTP server that answers every request with `status`,
  # like llama-server's /health while loading (503) and when ready (200).
  defp fake_server(status) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test = self()

    pid =
      spawn_link(fn ->
        send(test, :listening)
        serve(listen, status)
      end)

    assert_receive :listening
    Application.put_env(:llm, :host, "127.0.0.1")
    Application.put_env(:llm, :port, port)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp serve(listen, status) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        _request = :gen_tcp.recv(socket, 0, 1_000)
        body = ~s({"status":"#{status}"})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
        )

        :gen_tcp.close(socket)
        serve(listen, status)

      {:error, _reason} ->
        :ok
    end
  end

  test "an open port that is still loading the model is running but not ready" do
    fake_server(503)

    assert LlamaServer.running?()
    refute LlamaServer.healthy?()
    refute LlamaServer.ready?()
  end

  test "ready once /health answers 200" do
    fake_server(200)

    assert LlamaServer.healthy?()
    assert LlamaServer.ready?()
  end

  test "nothing listening is neither running nor ready" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    Application.put_env(:llm, :host, "127.0.0.1")
    Application.put_env(:llm, :port, port)

    refute LlamaServer.running?()
    refute LlamaServer.ready?()
  end
end
