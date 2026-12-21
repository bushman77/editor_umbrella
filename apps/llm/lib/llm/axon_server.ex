defmodule Llm.AxonServer do
  @moduledoc """
  Status checks for the out-of-process Axon/Bumblebee server
  (`apps/llm_server`), used when the `:llm` backend is `:axon`.

  Everything here goes over HTTP. That is on purpose: `apps/llm` must not
  depend on `apps/llm_server`, or every editor install would pull in Nx, EXLA
  and a ~200 MB XLA archive whether or not it uses them. The only coupling is
  the address, which both apps read from the same `:llm` host/port config.

  The status map is shaped like `Llm.LlamaServer.status/0` so
  `EditorWeb.SettingsMenu` renders it unchanged.
  """

  @health_timeout_ms 2_000

  # Shown in the settings menu through `inspect/1`, so it is a sentence.
  @foreign_server "another server is listening on this port (llama-server?); " <>
                    "stop it and restart the editor"

  @type health :: {:ok, String.t() | nil} | {:loading, String.t() | nil} | {:error, term()}

  @doc """
  Asks `/health` how the serving is doing.

    * `{:ok, model}` - the model is loaded and the server answers.
    * `{:loading, model}` - the server is up, the weights are not in yet.
    * `{:error, reason}` - nothing is listening, or it reported a failure.

  A 200 without a `"model"` string means something else holds the port --
  llama-server's own `/health` answers `{"status":"ok"}` and nothing more.
  Reporting that as ready would tell the editor it is talking to the Axon
  serving when it is really talking to llama.cpp.
  """
  @spec health() :: health()
  def health do
    case Req.get(health_url(),
           retry: false,
           receive_timeout: @health_timeout_ms,
           connect_options: [timeout: @health_timeout_ms]
         ) do
      {:ok, %Req.Response{status: 200, body: %{"model" => model}}} when is_binary(model) ->
        {:ok, model}

      {:ok, %Req.Response{status: 200}} ->
        {:error, @foreign_server}

      {:ok, %Req.Response{status: 503, body: %{"error" => error}}} when not is_nil(error) ->
        {:error, error}

      {:ok, %Req.Response{status: 503, body: body}} ->
        {:loading, model(body)}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc "True once the model is loaded."
  @spec ready?() :: boolean()
  def ready?, do: match?({:ok, _model}, health())

  @doc """
  Status in `Llm.status/0`'s shape.

  There is no `started_by_app?` concept: `llm_server` is an OTP application in
  this umbrella, started and stopped with the editor, not an OS process this
  app owns.
  """
  @spec status() :: map()
  def status do
    base = %{
      enabled?: true,
      backend: :axon,
      started_by_app?: true,
      last_exit_status: nil,
      profile: Application.get_env(:llm, :profile)
    }

    case health() do
      {:ok, model} ->
        # `health/0` only returns `{:ok, model}` with a model name, so there is
        # nothing to fall back to here.
        Map.merge(base, %{
          running?: true,
          ready?: true,
          starting?: false,
          error: nil,
          model_name: model
        })

      {:loading, model} ->
        Map.merge(base, %{
          running?: true,
          ready?: false,
          starting?: true,
          error: nil,
          model_name: model || default_model_name()
        })

      {:error, reason} ->
        Map.merge(base, %{
          running?: false,
          ready?: false,
          starting?: false,
          error: {:axon_server_unavailable, reason},
          model_name: default_model_name()
        })
    end
  end

  @doc """
  Waits until the serving reports ready, which on a cold start includes
  downloading weights and compiling the XLA executable.
  """
  @spec wait_until_ready(timeout()) :: :ok | {:error, :startup_timeout}
  def wait_until_ready(timeout_ms \\ startup_wait_ms()) do
    do_wait(System.monotonic_time(:millisecond) + timeout_ms)
  end

  @doc "`:ok` when a request can be sent now; an error with the reason when not."
  @spec ensure_ready() :: :ok | {:error, term()}
  def ensure_ready do
    case health() do
      {:ok, _model} -> :ok
      {:loading, _model} -> wait_until_ready()
      {:error, reason} -> {:error, {:axon_server_unavailable, reason}}
    end
  end

  defp do_wait(deadline_ms) do
    cond do
      ready?() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline_ms ->
        {:error, :startup_timeout}

      true ->
        Process.sleep(Application.get_env(:llm, :poll_interval_ms, 500))
        do_wait(deadline_ms)
    end
  end

  defp model(%{"model" => model}) when is_binary(model), do: model
  defp model(_body), do: nil

  @doc false
  @spec foreign_server_message() :: String.t()
  def foreign_server_message, do: @foreign_server

  defp default_model_name do
    Application.get_env(:llm_server, :model, Application.get_env(:llm, :model_name))
  end

  # Long enough to ride out a warm start, short enough that a question asked
  # during a cold start comes back as "not ready" instead of hanging: the
  # first boot downloads weights and compiles an XLA executable, which takes
  # minutes, and the settings menu reports the progress meanwhile.
  defp startup_wait_ms do
    Application.get_env(:llm, :axon_startup_wait_ms, 60_000)
  end

  defp health_url do
    host =
      case to_string(Application.get_env(:llm, :host, "127.0.0.1")) do
        "0.0.0.0" -> "127.0.0.1"
        other -> other
      end

    "http://#{host}:#{Application.get_env(:llm, :port, 8000)}/health"
  end
end
