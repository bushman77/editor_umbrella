defmodule Llm.Application do
  @moduledoc false

  use Application

  @llama_shutdown_timeout 30_000

  @impl true
  def start(_type, _args) do
    # Saved UI settings (model profile, temperature, tool rounds) must be in
    # place before LlamaServer reads the config to launch llama-server.
    Llm.Settings.load() |> Llm.Settings.apply(boot?: true)

    opts = [strategy: :one_for_one, name: Llm.Supervisor]
    Supervisor.start_link(child_specs(), opts)
  end

  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    [
      {Llm.ConversationStore, []},
      {Llm.Conversation, []},
      {Llm.ProjectMemory.Cache, []},
      {Llm.TokenCount, []},
      {Llm.Memory.Journal, []}
    ] ++ embeddings_server_child_specs() ++ llama_server_child_specs()
  end

  # The embeddings server starts eager and stays warm for the lifetime of
  # the app. Gated on `config :llm, :embeddings, start_server` so tests can
  # run the client path with mocks without spawning a real llama-server.
  # `enabled` (checked by Llm.Embeddings.embed/2) stays separate so the
  # client can be disabled without touching the supervised process.
  defp embeddings_server_child_specs do
    if embeddings_server_enabled?() and Llm.backend() != :venice do
      [Supervisor.child_spec({Llm.EmbeddingsServer, []}, shutdown: @llama_shutdown_timeout)]
    else
      []
    end
  end

  # The :http backend supervises an external llama-server; the :cpp backend
  # holds an in-process model handle instead. Only one of them runs.
  defp llama_server_child_specs do
    cond do
      not Application.get_env(:llm, :enabled, true) -> []
      Llm.backend() == :venice -> []
      Llm.backend() == :cpp -> [{Llm.CppModel, []}]
      true -> [Supervisor.child_spec({Llm.LlamaServer, []}, shutdown: @llama_shutdown_timeout)]
    end
  end

  defp embeddings_server_enabled? do
    Application.get_env(:llm, :embeddings, []) |> Keyword.get(:start_server, false)
  end
end
