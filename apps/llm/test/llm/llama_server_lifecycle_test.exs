defmodule Llm.LlamaServerLifecycleTest do
  # Not async: changes :llm application env.
  use ExUnit.Case, async: false

  @env_keys [
    :bundled_libs,
    :llama_dir,
    :llama_server_path,
    :model,
    :port,
    :tcp_connect_timeout_ms
  ]

  setup do
    saved = Map.new(@env_keys, &{&1, Application.fetch_env(:llm, &1)})

    dir = Path.join(System.tmp_dir!(), "llama_lifecycle_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, free_port} = :inet.port(socket)
    :gen_tcp.close(socket)

    Application.put_env(:llm, :llama_dir, dir)
    Application.put_env(:llm, :llama_server_path, "llama-server")
    Application.put_env(:llm, :model, Path.join(dir, "missing.gguf"))
    Application.put_env(:llm, :port, free_port)
    Application.put_env(:llm, :tcp_connect_timeout_ms, 200)

    on_exit(fn ->
      File.rm_rf!(dir)

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    %{dir: dir}
  end

  test "a missing executable is reported in status instead of crashing", %{dir: dir} do
    pid = start_supervised!({Llm.LlamaServer, name: :lifecycle_missing_exe, eager_start: true})

    status = GenServer.call(pid, :status)

    assert status.error == {:executable_not_found, Path.join(dir, "llama-server")}
    refute status.ready?
    refute status.starting?
    assert Process.alive?(pid)
  end

  test "a missing model is reported, and restart reports it again", %{dir: dir} do
    executable = Path.join(dir, "llama-server")
    File.write!(executable, "#!/bin/sh\nexit 0\n")
    File.chmod!(executable, 0o755)

    pid = start_supervised!({Llm.LlamaServer, name: :lifecycle_missing_model, eager_start: true})
    model = Path.join(dir, "missing.gguf")

    assert GenServer.call(pid, :status).error == {:model_not_found, model}
    assert GenServer.call(pid, :restart) == {:error, {:model_not_found, model}}
    assert Process.alive?(pid)
  end

  test "bundled libraries are prepended only for the server process", %{dir: dir} do
    original = System.get_env("LD_LIBRARY_PATH")
    Application.put_env(:llm, :bundled_libs, true)
    File.touch!(Llm.LlamaServer.model_path())
    executable = Path.join(dir, "llama-server")

    File.write!(executable, ~S"""
    #!/bin/sh
    printf '%s' "$LD_LIBRARY_PATH" > libs.tmp
    mv libs.tmp libs
    """)

    File.chmod!(executable, 0o755)

    start_supervised!({Llm.LlamaServer, name: :lifecycle_bundled, eager_start: true})
    path = Path.join(dir, "libs")
    for _ <- 1..100, not File.exists?(path), do: Process.sleep(10)

    expected = if original in [nil, ""], do: dir, else: dir <> ":" <> original
    assert File.read!(path) == expected
    assert System.get_env("LD_LIBRARY_PATH") == original
  end

  test "init does not start a server unless asked", %{dir: dir} do
    executable = Path.join(dir, "llama-server")
    File.write!(executable, "#!/bin/sh\nexit 0\n")
    File.chmod!(executable, 0o755)

    pid = start_supervised!({Llm.LlamaServer, name: :lifecycle_lazy})

    status = GenServer.call(pid, :status)

    # Nothing was attempted, so there is nothing to report either way: a
    # model loads on the first request (Llm.ensure_backend_ready/0), not at
    # application start.
    assert status.error == nil
    refute status.started_by_app?
    refute status.ready?
  end

  test "status names the active profile and model" do
    pid = start_supervised!({Llm.LlamaServer, name: :lifecycle_status})

    status = GenServer.call(pid, :status)

    assert status.profile == Application.get_env(:llm, :profile)
    assert is_binary(status.model_name)
    assert String.ends_with?(status.model_path, "missing.gguf")
  end
end
