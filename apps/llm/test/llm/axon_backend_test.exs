defmodule Llm.AxonBackendTest do
  # Not async: moves the :llm backend config around.
  use ExUnit.Case, async: false

  setup do
    saved = Map.new([:backend, :enabled, :host, :port], &{&1, Application.fetch_env(:llm, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    :ok
  end

  defp put_backend(backend), do: Application.put_env(:llm, :backend, backend)

  # Points the health check at a port nothing is listening on, so the test
  # does not pass or fail depending on whether a llama-server happens to be
  # running on 8000 on the developer's machine.
  defp point_at_closed_port do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)

    Application.put_env(:llm, :host, "127.0.0.1")
    Application.put_env(:llm, :port, port)
  end

  test "LLM_BACKEND=axon selects the axon backend" do
    put_backend(:axon)

    assert Llm.backend() == :axon
  end

  test "the axon backend keeps the HTTP client, because the protocol is the same" do
    put_backend(:axon)

    assert Llm.client() == Llm.Client
  end

  test "the axon backend supervises no llama-server and no in-process model" do
    put_backend(:axon)

    specs = Llm.Application.child_specs()

    refute Enum.any?(specs, &match?({Llm.LlamaServer, []}, &1))
    refute Enum.any?(specs, &match?({Llm.CppModel, []}, &1))
    assert Enum.any?(specs, &match?({Llm.Conversation, []}, &1))
  end

  test "there is no server for the editor to restart under the axon backend" do
    put_backend(:axon)

    assert Llm.restart_server() == {:error, :no_server_to_restart}
  end

  test "an unset backend still means llama-server over HTTP" do
    Application.delete_env(:llm, :backend)

    assert Llm.backend() == :http
    assert Llm.client() == Llm.Client
    assert Enum.any?(Llm.Application.child_specs(), &match?({Llm.LlamaServer, []}, &1))
  end

  test "status reports the axon backend and why it cannot be reached" do
    put_backend(:axon)
    point_at_closed_port()

    status = Llm.status()

    assert status.backend == :axon
    assert status.enabled?
    # Nothing is listening, so the server is reported unreachable rather than
    # ready -- and the map still has every key the settings menu reads, so
    # the UI needs no change.
    refute status.ready?
    assert match?({:axon_server_unavailable, _reason}, status.error)
    assert Map.has_key?(status, :model_name)
    assert Map.has_key?(status, :starting?)
    assert Map.has_key?(status, :started_by_app?)
  end

  test "a disabled llm app stays quiet whatever the backend" do
    put_backend(:axon)
    Application.put_env(:llm, :enabled, false)

    specs = Llm.Application.child_specs()

    assert Llm.status() == %{enabled?: false, ready?: false, reason: :llm_disabled}
    assert Llm.chat("hello") == {:error, :llm_disabled}
    refute Enum.any?(specs, &match?({Llm.LlamaServer, []}, &1))
    assert Enum.any?(specs, &match?({Llm.Conversation, []}, &1))
  end
end
