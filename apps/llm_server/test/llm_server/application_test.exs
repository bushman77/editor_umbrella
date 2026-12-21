defmodule LlmServer.ApplicationTest do
  # Not async: moves the :llm_server enabled flag and port around.
  use ExUnit.Case, async: false

  setup do
    saved = Map.new([:enabled, :port], &{&1, Application.fetch_env(:llm_server, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm_server, key, value)
        {key, :error} -> Application.delete_env(:llm_server, key)
      end)
    end)

    :ok
  end

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)

    port
  end

  defp occupied_port do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)

    port
  end

  test "the tree is empty while the editor runs on llama.cpp" do
    Application.put_env(:llm_server, :enabled, false)

    assert LlmServer.Application.child_specs() == []
  end

  test "a free port gets the loader and the web server" do
    Application.put_env(:llm_server, :enabled, true)
    Application.put_env(:llm_server, :port, free_port())

    specs = LlmServer.Application.child_specs()

    assert Enum.any?(specs, &match?({LlmServer.Serving, []}, &1))
    assert Enum.any?(specs, &match?({Bandit, _options}, &1))
  end

  test "a port already in use starts nothing at all, and is not a boot failure" do
    Application.put_env(:llm_server, :enabled, true)
    Application.put_env(:llm_server, :port, occupied_port())

    # Without a listener there is no /health for the loader's status to reach,
    # so loading the model would spend minutes and gigabytes of VRAM that no
    # request could use -- and would compete for that VRAM with whatever holds
    # the port.
    assert LlmServer.Application.child_specs() == []
  end
end
