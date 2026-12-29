defmodule Llm do
  @moduledoc """
  Public API for interacting with local and hosted LLM runtimes.
  """

  alias Llm.LlamaServer

  @type context :: Llm.Rag.context()
  @type chat_message :: %{required(:role) => String.t(), required(:content) => String.t()}
  @type chat_result :: {:ok, String.t()} | {:error, term()}

  @type status :: %{
          required(:enabled?) => boolean(),
          optional(:running?) => boolean(),
          optional(:ready?) => boolean(),
          optional(:started_by_app?) => boolean(),
          optional(:last_exit_status) => non_neg_integer() | nil,
          optional(:reason) => atom()
        }

  @spec chat(String.t() | [chat_message()], keyword()) :: chat_result()
  def chat(message, opts \\ [])

  def chat(message, opts) when is_binary(message) and is_list(opts) do
    chat([%{role: "user", content: message}], opts)
  end

  def chat(messages, opts) when is_list(messages) and is_list(opts) do
    if enabled?() do
      with :ok <- ensure_backend_ready() do
        client().chat(messages, opts)
      end
    else
      {:error, :llm_disabled}
    end
  end

  @doc """
  Sends a prompt or message list through the local tool-capable LLM loop.

  This is the public API wrapper around `Llm.ToolLoop`. Web/editor modules
  should call this instead of calling `Llm.ToolLoop` directly.
  """
  @spec tool_chat(String.t() | [map()], keyword()) :: {:ok, String.t() | map()} | {:error, term()}
  def tool_chat(message_or_messages, opts \\ [])

  def tool_chat(prompt, opts) when is_binary(prompt) and is_list(opts) do
    tool_chat([%{role: "user", content: prompt}], opts)
  end

  def tool_chat(messages, opts) when is_list(messages) and is_list(opts) do
    if enabled?() do
      with :ok <- ensure_backend_ready() do
        opts =
          opts
          |> Keyword.put_new(:max_tokens, Llm.Venice.setting(:max_tokens, 2_048))
          |> Keyword.put_new(:client, client())

        Llm.ToolLoop.run(messages, opts)
      end
    else
      {:error, :llm_disabled}
    end
  end

  @spec build_context(String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, context()} | {:error, term()}
  def build_context(root_path, selected_file, question, opts \\ [])
      when is_binary(root_path) and is_binary(question) do
    Llm.Rag.build_context(root_path, selected_file, question, opts)
  end

  @spec status() :: status()
  def status do
    cond do
      not enabled?() ->
        %{enabled?: false, ready?: false, reason: :llm_disabled}

      backend() == :venice ->
        case Llm.Venice.ready() do
          :ok -> %{enabled?: true, ready?: true, backend: :venice}
          {:error, reason} -> %{enabled?: true, ready?: false, backend: :venice, reason: reason}
        end

      backend() == :cpp ->
        cpp_status()

      true ->
        LlamaServer.status()
        |> Map.put(:enabled?, true)
        |> Map.put(:backend, :http)
    end
  end

  defp cpp_status do
    case Llm.CppModel.handle() do
      {:ok, _model} ->
        %{enabled?: true, ready?: true, backend: :cpp}

      {:error, reason} ->
        %{enabled?: true, ready?: false, backend: :cpp, reason: reason}
    end
  end

  @doc """
  Restarts llama-server with the current config, e.g. after a profile switch.
  Blocks until the old process is gone and the new one is launched (not
  until the model has finished loading; poll `status/0` for that).
  """
  @spec restart_server() :: :ok | {:error, term()}
  def restart_server do
    cond do
      not enabled?() -> {:error, :llm_disabled}
      backend() in [:cpp, :venice] -> {:error, :no_server_to_restart}
      true -> LlamaServer.restart()
    end
  end

  @doc """
  Stops the llama-server managed by Llm.LlamaServer. Synchronous: waits for
  terminate/2 to kill the child process and free the port. A :normal exit
  does not restart the child.
  """
  @spec stop_server() :: :ok | {:error, :not_running}
  def stop_server do
    case GenServer.whereis(Llm.LlamaServer) do
      nil -> {:error, :not_running}
      pid -> GenServer.stop(pid, :normal, 30_000)
    end
  end

  @spec ready?() :: boolean()
  def ready? do
    cond do
      not enabled?() -> false
      backend() == :venice -> Llm.Venice.ready() == :ok
      backend() == :cpp -> match?({:ok, _model}, Llm.CppModel.handle())
      true -> LlamaServer.ready?()
    end
  end

  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:llm, :enabled, true)
  end

  @doc """
  Which inference backend is in use.

    * `:http` (default) runs llama-server as an external process and talks to
      it over HTTP. Supports vision and stop sequences.
    * `:cpp` loads the model in-process through LlamaCppEx NIFs. No vision:
      a profile with an `mmproj` is refused rather than silently losing image
      input.
  """
  @spec backend() :: :http | :cpp | :venice
  def backend do
    case Process.get({__MODULE__, :backend}) || Application.get_env(:llm, :backend, :http) do
      :venice -> :venice
      :cpp -> if vision_profile?(), do: :http, else: :cpp
      _other -> :http
    end
  end

  @doc """
  Makes sure the configured backend can serve a request.

  `:http` starts llama-server if it is not already up. `:cpp` has nothing to
  start -- the model is loaded by `Llm.CppModel` at boot -- so this only
  reports whether the handle is there.
  """
  @spec ensure_backend_ready() :: :ok | {:error, term()}
  def ensure_backend_ready do
    case backend() do
      :venice ->
        Llm.Venice.ready()

      :cpp ->
        with {:ok, _model} <- Llm.CppModel.handle(), do: :ok

      :http ->
        LlamaServer.ensure_running()
    end
  end

  @doc "The client module for the configured backend."
  @spec client() :: module()
  def client do
    case backend() do
      :cpp -> Llm.CppClient
      backend when backend in [:http, :venice] -> Llm.Client
    end
  end

  @doc "Runs one synchronous operation on the selected backend in the calling process."
  @spec with_backend(:http | :cpp | :venice, (-> result)) :: result when result: var
  def with_backend(provider, fun) when provider in [:http, :cpp, :venice] do
    key = {__MODULE__, :backend}
    previous = Process.put(key, provider)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc "Checks a session provider and starts the lazy local manager if needed."
  @spec select_provider(String.t()) :: {:ok, :http | :cpp | :venice} | {:error, atom()}
  def select_provider("venice") do
    with :ok <- Llm.Venice.ready(), do: {:ok, :venice}
  end

  def select_provider("local") do
    cond do
      not enabled?() ->
        {:error, :llm_disabled}

      backend() == :cpp ->
        {:ok, :cpp}

      Process.whereis(LlamaServer) != nil ->
        {:ok, :http}

      true ->
        case Supervisor.start_child(Llm.Supervisor, {LlamaServer, []}) do
          {:ok, _pid} -> {:ok, :http}
          {:error, {:already_started, _pid}} -> {:ok, :http}
          _ -> {:error, :local_unavailable}
        end
    end
  catch
    :exit, _ -> {:error, :local_unavailable}
  end

  def select_provider(_), do: {:error, :invalid_provider}

  # LlamaCppEx does not link libmtmd, so it cannot accept images at all.
  # Falling back to HTTP keeps screenshot investigation working instead of
  # quietly dropping the projector.
  defp vision_profile? do
    case Llm.Profiles.fetch(Llm.Profiles.current()) do
      {:ok, %{mmproj: path}} when is_binary(path) -> true
      _other -> false
    end
  end
end
