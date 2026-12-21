defmodule Llm.Application do
  @moduledoc false

  use Application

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
      {Llm.TokenCount, []}
    ] ++ llama_server_child_specs()
  end

  # The :http backend supervises an external llama-server; the :cpp backend
  # holds an in-process model handle instead; the :axon backend is served by
  # the sibling `llm_server` app, which owns its own tree. Only one runs.
  defp llama_server_child_specs do
    cond do
      not Application.get_env(:llm, :enabled, true) -> []
      Llm.backend() == :axon -> []
      Llm.backend() == :cpp -> [{Llm.CppModel, []}]
      true -> [{Llm.LlamaServer, []}]
    end
  end
end
