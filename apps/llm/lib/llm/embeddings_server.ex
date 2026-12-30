defmodule Llm.EmbeddingsServer do
  @moduledoc """
  Starts and monitors a local `llama-server` process dedicated to embeddings.

  Responsibilities:

    * Start the embedding `llama-server` eagerly at boot.
    * Reuse an already-running server if one exists on the configured port.
    * Wait until the server accepts TCP connections and `/health` is 200.
    * Report runtime status, including why it could not start.
    * Restart the OS process if it exits unexpectedly.

  Unlike `Llm.LlamaServer`, this server starts eager and never releases
  VRAM: embeddings must be available "from the word go" and stay warm for
  the lifetime of the app. There is no profile switching and no
  `hold_for_request`/`release_after_request` lifecycle.
  """

  use GenServer
  require Logger

  @default_host "127.0.0.1"
  @default_port 8091
  @default_model "jina-embeddings-v2-base-code"
  @default_model_path "~/models/embeddings/jina-embeddings-v2-base-code-q8_0.gguf"
  @default_llama_dir "~/llama.cpp"
  @default_llama_server_path "build/bin/llama-server"
  @default_threads 4
  @default_gpu_layers 0
  @default_context_size 2048
  @default_pooling "mean"
  @default_startup_wait_ms 30_000
  @default_poll_interval_ms 500
  @default_tcp_connect_timeout_ms 1_000
  @default_stop_wait_ms 15_000
  @default_kill_wait_ms 5_000

  defstruct port: nil,
            started_by_app?: false,
            last_exit_status: nil,
            error: nil

  @type start_error ::
          {:executable_not_found, String.t()}
          | {:model_not_found, String.t()}
          | {:spawn_failed, term()}

  @type status :: %{
          running?: boolean(),
          ready?: boolean(),
          starting?: boolean(),
          started_by_app?: boolean(),
          last_exit_status: non_neg_integer() | nil,
          error: start_error() | nil,
          model: String.t(),
          model_path: String.t(),
          host: String.t(),
          port: non_neg_integer()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec ensure_running() :: :ok | {:error, :startup_timeout}
  def ensure_running do
    GenServer.call(__MODULE__, :ensure_running, :infinity)
  end

  @spec status() :: status()
  def status do
    GenServer.call(__MODULE__, :status, :infinity)
  end

  @doc "True once `/health` answers 200 (model loaded)."
  @spec ready?() :: boolean()
  def ready? do
    running?() and healthy?()
  end

  @doc "True when `/health` answers 200 (model loaded)."
  @spec healthy?() :: boolean()
  def healthy? do
    case Req.get(health_url(),
           retry: false,
           receive_timeout: tcp_connect_timeout_ms(),
           connect_options: [timeout: tcp_connect_timeout_ms()]
         ) do
      {:ok, %Req.Response{status: 200}} -> true
      _not_ready -> false
    end
  end

  @doc "True when something accepts connections on the server port (maybe still loading)."
  @spec running?() :: boolean()
  def running? do
    case :gen_tcp.connect(tcp_host(), port(), [:binary, active: false], tcp_connect_timeout_ms()) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  @spec wait_until_ready(timeout()) :: :ok | {:error, :startup_timeout}
  def wait_until_ready(timeout_ms \\ startup_wait_ms()) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until_ready(deadline_ms)
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(_opts) do
    # Lets terminate/2 stop the embedding server we started on shutdown.
    Process.flag(:trap_exit, true)

    # Eager start: embeddings must be available from boot, unlike the chat
    # server which is lazy so VRAM is only consumed on the first request.
    # Gated on `start_server` so the GenServer can exist without spawning
    # the OS process (tests, CI without the model file).
    if start_server?() do
      {:ok, %__MODULE__{}, {:continue, :ensure_started}}
    else
      {:ok, %__MODULE__{}}
    end
  end

  @impl true
  def terminate(_reason, state) do
    stop_owned(state)
    :ok
  end

  @impl true
  def handle_continue(:ensure_started, state) do
    {:noreply, ensure_started(state)}
  end

  @impl true
  def handle_call(:ensure_running, _from, state) do
    state = ensure_started(state)
    {:reply, wait_until_ready(), state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    running? = running?()
    ready? = running? and healthy?()

    status = %{
      running?: running?,
      ready?: ready?,
      starting?: (state.port != nil or running?) and not ready?,
      started_by_app?: state.started_by_app?,
      last_exit_status: state.last_exit_status,
      error: state.error,
      model: model_alias(),
      model_path: model_path(),
      host: host(),
      port: port()
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info({port, {:exit_status, exit_status}}, %{port: port} = state) do
    Logger.warning("embeddings llama-server exited with status #{exit_status}")

    new_state = %{state | port: nil, started_by_app?: false, last_exit_status: exit_status}

    # Auto-restart: embeddings should stay up. If the start fails again the
    # error is recorded in state and the supervisor leaves us alone.
    {:noreply, ensure_started(new_state)}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    log_server_output(data)
    {:noreply, state}
  end

  @impl true
  def handle_info(_message, state) do
    {:noreply, state}
  end

  # ---------------------------------------------------------------------------
  # Startup helpers
  # ---------------------------------------------------------------------------

  defp ensure_started(state) do
    cond do
      running?() ->
        Logger.info("embeddings llama-server is already running on #{endpoint()}")
        state

      state.port != nil ->
        Logger.info("embeddings llama-server process is already starting")
        state

      true ->
        Logger.info("starting embeddings llama-server on #{endpoint()}")

        case start_llama_server() do
          {:ok, port} ->
            %{state | port: port, started_by_app?: true, error: nil, last_exit_status: nil}

          {:error, reason} ->
            Logger.error("embeddings llama-server not started: #{inspect(reason)}")
            %{state | port: nil, started_by_app?: false, error: reason}
        end
    end
  end

  defp start_llama_server do
    executable = executable_path()
    model = model_path()

    cond do
      not File.regular?(executable) ->
        {:error, {:executable_not_found, executable}}

      not File.regular?(model) ->
        {:error, {:model_not_found, model}}

      true ->
        port =
          Llm.LlamaProcess.open(executable, server_args(), [
            :binary,
            :exit_status,
            :use_stdio,
            :stderr_to_stdout,
            env: server_env(executable),
            cd: llama_dir()
          ])

        {:ok, port}
    end
  rescue
    error in ErlangError -> {:error, {:spawn_failed, error.original}}
  end

  defp server_env(_executable), do: []

  defp stop_owned(%{port: port, started_by_app?: true} = state) when is_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} ->
          signal(os_pid, "TERM")
          os_pid

        nil ->
          nil
      end

    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    case wait_until_stopped(System.monotonic_time(:millisecond) + @default_stop_wait_ms) do
      :ok ->
        :ok

      :timeout ->
        Logger.warning(
          "embeddings llama-server ignored SIGTERM after #{@default_stop_wait_ms}ms, sending SIGKILL"
        )

        if os_pid, do: signal(os_pid, "KILL")
        wait_until_stopped(System.monotonic_time(:millisecond) + @default_kill_wait_ms)
    end

    %{state | port: nil, started_by_app?: false}
  end

  defp stop_owned(state), do: state

  defp signal(os_pid, name) do
    System.cmd("kill", ["-" <> name, Integer.to_string(os_pid)], stderr_to_stdout: true)
  end

  defp wait_until_stopped(deadline_ms) do
    cond do
      not running?() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline_ms ->
        :timeout

      true ->
        Process.sleep(250)
        wait_until_stopped(deadline_ms)
    end
  end

  # apps/llm/lib/llm/embeddings_server.ex

  @doc false
  @spec server_args() :: [String.t()]
  def server_args do
    options = [
      {"-m", model_path()},
      {"--alias", model_alias()},
      {"--embedding", true},
      {"--pooling", pooling()},
      {"-ngl", gpu_layers()},
      {"-t", threads()},
      {"-c", context_size()},
      {"-ub", ubatch()},
      {"--host", host()},
      {"--port", port()}
    ]

    Enum.flat_map(options, &to_argv/1) ++ extra_args()
  end

  defp to_argv({_flag, nil}), do: []
  defp to_argv({_flag, false}), do: []
  defp to_argv({flag, true}), do: [flag]
  defp to_argv({flag, value}), do: [flag, to_string(value)]

  # ---------------------------------------------------------------------------
  # Readiness helpers
  # ---------------------------------------------------------------------------

  defp do_wait_until_ready(deadline_ms) do
    cond do
      ready?() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline_ms ->
        {:error, :startup_timeout}

      true ->
        Process.sleep(poll_interval_ms())
        do_wait_until_ready(deadline_ms)
    end
  end

  # ---------------------------------------------------------------------------
  # Path / config helpers
  # ---------------------------------------------------------------------------

  defp model_path do
    Path.expand(config(:model_path, @default_model_path))
  end

  defp model_alias do
    config(:model, @default_model)
  end

  defp llama_dir do
    Path.expand(config(:llama_dir, @default_llama_dir))
  end

  defp executable_path do
    Path.join(llama_dir(), config(:llama_server_path, @default_llama_server_path))
  end

  defp pooling do
    config(:pooling, @default_pooling)
  end

  defp threads do
    config(:threads, @default_threads)
  end

  defp gpu_layers do
    config(:gpu_layers, @default_gpu_layers)
  end

  defp context_size do
    config(:context_size, @default_context_size)
  end

  defp context_size do
    config(:context_size, @default_context_size)
  end

  defp ubatch do
    config(:ubatch, context_size())
  end

  defp extra_args do
    config(:extra_args, [])
  end

  defp host do
    config(:host, @default_host)
  end

  defp port do
    config(:port, @default_port)
  end

  defp startup_wait_ms do
    config(:startup_wait_ms, @default_startup_wait_ms)
  end

  defp poll_interval_ms do
    config(:poll_interval_ms, @default_poll_interval_ms)
  end

  defp tcp_connect_timeout_ms do
    config(:tcp_connect_timeout_ms, @default_tcp_connect_timeout_ms)
  end

  defp start_server? do
    Application.get_env(:llm, :embeddings, []) |> Keyword.get(:start_server, false)
  end

  defp config(key, default) do
    Application.get_env(:llm, :embeddings, []) |> Keyword.get(key, default)
  end

  defp health_url do
    host =
      case to_string(host()) do
        "0.0.0.0" -> "127.0.0.1"
        other -> other
      end

    "http://#{host}:#{port()}/health"
  end

  defp endpoint do
    "#{host()}:#{port()}"
  end

  defp tcp_host do
    host() |> to_string() |> String.to_charlist()
  end

  defp log_server_output(data) do
    data
    |> String.trim()
    |> case do
      "" ->
        :ok

      line ->
        Logger.debug("[embeddings llama-server] #{line}")
    end
  end
end
