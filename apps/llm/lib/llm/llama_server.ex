defmodule Llm.LlamaServer do
  @moduledoc """
  Starts and monitors a local `llama-server` process.

  Responsibilities:

    * Start `llama-server` when the app boots.
    * Reuse an already-running server if one exists.
    * Wait until the server accepts TCP connections.
    * Report runtime status, including why it could not start.
    * Restart it (for example after switching model profile).

  This module owns the OS process only when it starts it itself. A missing
  executable or model is recorded in the status instead of crashing, so the
  rest of the `:llm` app (conversations, project memory) keeps running.
  """

  use GenServer
  require Logger

  @default_model_name "Qwen/Qwen3-4B-Instruct-2507"
  @default_model_path "~/models/qwen3-4b-instruct-2507/Qwen_Qwen3-4B-Instruct-2507-Q5_K_M.gguf"
  @default_llama_dir "~/llama.cpp"
  @default_llama_server_path "build/bin/llama-server"
  @default_host "127.0.0.1"
  @default_port 8000
  @default_jinja true
  @default_reasoning "auto"
  @default_flash_attention "on"
  @default_gpu_layers "auto"
  @default_parallel_slots 1
  @default_context_size 32_768
  @default_max_tokens 16_384
  @default_batch_size 2_048
  @default_micro_batch_size 512
  @default_startup_wait_ms 180_000
  @default_poll_interval_ms 500
  @default_tcp_connect_timeout_ms 1_000

  @default_stop_wait_ms 15_000
  @default_kill_wait_ms 5_000

  defstruct port: nil,
            started_by_app?: false,
            last_exit_status: nil,
            error: nil,
            # Requests currently in flight, for release_after_request/0. A bare
            # stop-when-done would have one tab's finished question kill the
            # model out from under another tab's running one.
            in_flight: 0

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
          profile: String.t() | nil,
          model_name: String.t(),
          model_path: String.t()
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

  @doc """
  Marks a request as started, so `release_after_request/0` knows one is in
  flight. Pair it with `release_after_request/0` in an `after` block.
  """
  @spec hold_for_request() :: :ok
  def hold_for_request, do: GenServer.call(__MODULE__, :hold_for_request)

  @doc """
  Marks a request as finished and, when `config :llm, stop_after_request: true`
  and nothing else is in flight, stops the llama-server this app started.

  This is the long-running equivalent of what `mix bonsai.run` gets from
  `Application.stop(:llm)`: a server cannot stop its whole llm application
  after each question, but it can give the VRAM back and let the next request
  load the model again, since `Llm.ensure_backend_ready/0` already starts it
  on demand.

  Reloading costs a few seconds per question and throws away llama-server's
  prefix cache, so a follow-up question reprocesses its whole prompt. That is
  the trade for not holding the model between questions; set
  `stop_after_request: false` to keep it warm instead.
  """
  @spec release_after_request() :: :ok
  def release_after_request, do: GenServer.call(__MODULE__, :release_after_request, :infinity)

  @doc "True when a finished request should stop the server it was using."
  @spec stop_after_request?() :: boolean()
  def stop_after_request?, do: Application.get_env(:llm, :stop_after_request, false)

  @doc """
  Stops the llama-server this app started (if any) and starts it again with
  the current config. A server started outside the app cannot be restarted.
  """
  @spec restart() :: :ok | {:error, :not_owned | start_error()}
  def restart do
    GenServer.call(__MODULE__, :restart, :infinity)
  end

  @doc """
  True once the model is loaded and the server answers requests.
  llama-server opens its port before loading the model and answers
  `/health` with 503 until it is done, so an open port is not enough.
  """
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
  def init(opts) do
    # Lets terminate/2 stop the llama-server we started on shutdown.
    Process.flag(:trap_exit, true)

    # Lazy by default: starting the :llm application must not load a model.
    # `Llm.ensure_backend_ready/0` runs at the top of every chat/2 and
    # tool_chat/2, so the first real request starts the server -- which is
    # what makes "one model per call" possible for the Mix tasks. Booting
    # eagerly also meant `mix bonsai.stop` loaded a model in order to stop
    # one, `mix bonsai.eval --arm retrieval` loaded a model its own docs say
    # it does not need, and `mix test` loaded one too. Worse for the tasks:
    # the model began loading at app.start, before argv had been parsed, so
    # --model could never take effect.
    #
    # `eager_start: true` (or `config :llm, eager_start: true`) restores the
    # old behaviour for anyone who wants the model warm before the first
    # request lands.
    if eager_start?(opts) do
      {:ok, %__MODULE__{}, {:continue, :ensure_started}}
    else
      {:ok, %__MODULE__{}}
    end
  end

  defp eager_start?(opts) do
    Keyword.get(opts, :eager_start) ||
      Application.get_env(:llm, :eager_start, false)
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

  def handle_call(:hold_for_request, _from, %{in_flight: in_flight} = state) do
    {:reply, :ok, %{state | in_flight: in_flight + 1}}
  end

  def handle_call(:stop_process, _from, state) do
    {:reply, :ok, stop_owned(state)}
  end

  def handle_call(:release_after_request, _from, state) do
    {:reply, :ok, handle_release(state)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    running? = running?()
    ready? = running? and healthy?()

    status = %{
      running?: running?,
      ready?: ready?,
      # Our process is launching, or a server (ours or not) is loading its model.
      starting?: (state.port != nil or running?) and not ready?,
      started_by_app?: state.started_by_app?,
      in_flight: state.in_flight,
      last_exit_status: state.last_exit_status,
      error: state.error,
      profile: Application.get_env(:llm, :profile),
      model_name: model_alias(),
      model_path: model_path()
    }

    {:reply, status, state}
  end

  def handle_call(:restart, _from, state) do
    if running?() and not state.started_by_app? do
      {:reply, {:error, :not_owned}, state}
    else
      state = state |> stop_owned() |> ensure_started()
      reply = if state.error, do: {:error, state.error}, else: :ok

      {:reply, reply, state}
    end
  end

  @impl true
  def handle_info({port, {:exit_status, exit_status}}, %{port: port} = state) do
    Logger.warning("llama-server exited with status #{exit_status}")

    new_state = %{state | port: nil, started_by_app?: false, last_exit_status: exit_status}

    {:noreply, new_state}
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
        Logger.info("llama-server is already running on #{endpoint()}")

        state

      state.port != nil ->
        Logger.info("llama-server process is already starting")

        state

      true ->
        Logger.info("starting llama-server on #{endpoint()}")

        case start_llama_server() do
          {:ok, port} ->
            %{state | port: port, started_by_app?: true, error: nil, last_exit_status: nil}

          {:error, reason} ->
            Logger.error("llama-server not started: #{inspect(reason)}")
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

  # Keep the bundled CUDA libraries local to this child process.
  defp server_env(executable) do
    if Application.get_env(:llm, :bundled_libs, false) do
      path =
        [Path.dirname(executable), System.get_env("LD_LIBRARY_PATH")]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(":")

      [{~c"LD_LIBRARY_PATH", String.to_charlist(path)}]
    else
      []
    end
  end

  # Kills the OS process behind our port and waits for the TCP port to free
  # up, so the next start does not just reconnect to the old model.
  defp handle_release(%{in_flight: in_flight} = state) do
    state = %{state | in_flight: max(in_flight - 1, 0)}

    if state.in_flight == 0 and stop_after_request?() do
      Logger.info("Request finished; stopping llama-server to free VRAM")
      stop_owned(state)
    else
      state
    end
  end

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

    # SIGTERM alone is not enough for a model that is still mapping weights:
    # it can sit unresponsive past the deadline and outlive the task that
    # asked it to stop, holding VRAM. Escalate rather than warn and move on.
    case wait_until_stopped(System.monotonic_time(:millisecond) + @default_stop_wait_ms) do
      :ok ->
        :ok

      :timeout ->
        Logger.warning(
          "llama-server ignored SIGTERM after #{@default_stop_wait_ms}ms, sending SIGKILL"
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

  @doc """
  Stops the llama-server OS process but keeps the GenServer alive, so a later
  restart can start a new one without re-adding the child to the supervisor.
  """
  @spec stop_process() :: :ok
  def stop_process do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      _pid -> GenServer.call(__MODULE__, :stop_process, :infinity)
    end
  end

  @doc false
  @spec server_args() :: [String.t()]
  def server_args do
    options = [
      {"--model", model_path()},
      {"--alias", model_alias()},
      {"--jinja", Application.get_env(:llm, :jinja, @default_jinja)},
      {"--reasoning", reasoning()},
      {"--reasoning-format", reasoning_format()},
      {"--host", host()},
      {"--port", port()},
      {"--flash-attn", flash_attention()},
      {"--gpu-layers", gpu_layers()},
      {"--parallel", parallel_slots()},
      {"--ctx-size", context_size()},
      {"--n-predict", max_tokens()},
      {"--temp", Llm.Sampling.value(:temperature)},
      {"--top-p", Llm.Sampling.value(:top_p)},
      {"--top-k", Llm.Sampling.value(:top_k)},
      {"--min-p", Llm.Sampling.value(:min_p)},
      {"--presence-penalty", Llm.Sampling.value(:presence_penalty)},
      {"--batch-size", batch_size()},
      {"--ubatch-size", micro_batch_size()}
    ]

    Enum.flat_map(options, &to_argv/1) ++
      Llm.Vision.server_args() ++ Application.get_env(:llm, :extra_args, [])
  end

  # nil / false -> omitted, true -> bare flag, anything else -> flag + value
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
  # Path / formatting helpers
  # ---------------------------------------------------------------------------

  @spec model_path() :: String.t()
  def model_path do
    :llm
    |> Application.get_env(:model, @default_model_path)
    |> Path.expand()
  end

  defp model_alias do
    Application.get_env(
      :llm,
      :alias,
      Application.get_env(:llm, :model_name, @default_model_name)
    )
  end

  @spec base_url() :: String.t()
  def base_url do
    "http://#{host()}:#{port()}"
  end

  defp llama_dir do
    :llm
    |> Application.get_env(:llama_dir, @default_llama_dir)
    |> Path.expand()
  end

  defp executable_path do
    Path.join(llama_dir(), llama_server_path())
  end

  # Connect to the bound host, but use loopback when it binds every interface.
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
    host()
    |> to_string()
    |> String.to_charlist()
  end

  defp llama_server_path do
    Application.get_env(:llm, :llama_server_path, @default_llama_server_path)
  end

  defp host do
    Application.get_env(:llm, :host, @default_host)
  end

  defp port do
    Application.get_env(:llm, :port, @default_port)
  end

  defp reasoning do
    Application.get_env(:llm, :reasoning, @default_reasoning)
  end

  defp reasoning_format do
    Application.get_env(:llm, :reasoning_format)
  end

  defp flash_attention do
    Application.get_env(:llm, :flash_attention, @default_flash_attention)
  end

  defp gpu_layers do
    Application.get_env(:llm, :gpu_layers, @default_gpu_layers)
  end

  defp parallel_slots do
    Application.get_env(:llm, :parallel_slots, @default_parallel_slots)
  end

  defp context_size do
    Application.get_env(:llm, :context_size, @default_context_size)
  end

  defp max_tokens do
    Application.get_env(:llm, :max_tokens, @default_max_tokens)
  end

  defp batch_size do
    Application.get_env(:llm, :batch_size, @default_batch_size)
  end

  defp micro_batch_size do
    Application.get_env(:llm, :micro_batch_size, @default_micro_batch_size)
  end

  defp startup_wait_ms do
    Application.get_env(:llm, :startup_wait_ms, @default_startup_wait_ms)
  end

  defp poll_interval_ms do
    Application.get_env(:llm, :poll_interval_ms, @default_poll_interval_ms)
  end

  defp tcp_connect_timeout_ms do
    Application.get_env(:llm, :tcp_connect_timeout_ms, @default_tcp_connect_timeout_ms)
  end

  defp log_server_output(data) do
    data
    |> String.trim()
    |> case do
      "" ->
        :ok

      line ->
        Logger.debug("[llama-server] #{line}")
    end
  end
end
