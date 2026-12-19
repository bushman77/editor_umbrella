defmodule Llm.CppModel do
  @moduledoc """
  Owns the in-process `LlamaCppEx.Model` handle for `Llm.CppClient`.

  Loading a GGUF costs seconds and gigabytes, so the handle is loaded once and
  held here, the way `Llm.LlamaServer` holds the external process. This module
  only holds and hands out the handle; option translation and response shaping
  belong to `Llm.CppClient`.

  Not started by default. `Llm.Application` starts it only when the `:llm`
  `:backend` is `:cpp`, so a tree with no NIFs installed is unaffected.
  """

  use GenServer

  # Absent unless LLM_CPP_BACKEND=1 at deps.get time.
  @compile {:no_warn_undefined, LlamaCppEx}

  require Logger

  @type state :: %{model: term() | nil, path: String.t() | nil, error: term() | nil}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The loaded model handle, or an error explaining why there is none.

  `{:error, :not_started}` means the process is not running, which is the
  normal state unless the `:cpp` backend is configured.
  """
  @spec handle() :: {:ok, term()} | {:error, term()}
  def handle do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_started}
      pid -> GenServer.call(pid, :handle, :infinity)
    end
  end

  @doc "True when the NIF library is compiled in and loadable."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(LlamaCppEx)

  @impl true
  def init(opts) do
    # Loading can take a while; do not block the supervisor's start.
    {:ok, %{model: nil, path: nil, error: nil}, {:continue, {:load, opts}}}
  end

  @impl true
  def handle_continue({:load, opts}, state) do
    {:noreply, load(opts, state)}
  end

  @impl true
  def handle_call(:handle, _from, %{model: nil, error: error} = state) do
    {:reply, {:error, error || :not_loaded}, state}
  end

  def handle_call(:handle, _from, %{model: model} = state) do
    {:reply, {:ok, model}, state}
  end

  defp load(opts, state) do
    path = Keyword.get(opts, :path) || Llm.LlamaServer.model_path()

    cond do
      not available?() ->
        fail(state, path, :llama_cpp_ex_not_available)

      not File.regular?(path) ->
        fail(state, path, {:model_not_found, path})

      true ->
        do_load(path, opts, state)
    end
  end

  defp do_load(path, opts, state) do
    with :ok <- LlamaCppEx.init(),
         {:ok, model} <- LlamaCppEx.load_model(path, load_opts(opts)) do
      Logger.info(
        "Llm.CppModel loaded #{Path.basename(path)} in-process. " <>
          "This backend has no vision support and no stop sequences: " <>
          "image turns and loop-stopping fall to the llama-server backend."
      )

      %{state | model: model, path: path, error: nil}
    else
      {:error, reason} -> fail(state, path, reason)
      other -> fail(state, path, {:unexpected_load_result, other})
    end
  rescue
    error -> fail(state, path, error)
  end

  # -1 offloads every layer. The profile's gpu_layers is the number of layers
  # that fit, so it is passed through unchanged rather than guessed at here.
  defp load_opts(opts) do
    case Keyword.get(opts, :n_gpu_layers) || Application.get_env(:llm, :gpu_layers) do
      nil -> []
      layers -> [n_gpu_layers: layers]
    end
  end

  defp fail(state, path, reason) do
    Logger.error("Llm.CppModel could not load #{inspect(path)}: #{inspect(reason)}")
    %{state | model: nil, path: path, error: reason}
  end
end
