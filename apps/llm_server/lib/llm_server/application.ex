defmodule LlmServer.Application do
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    opts = [strategy: :one_for_one, name: LlmServer.Supervisor]

    Supervisor.start_link(child_specs(), opts)
  end

  @doc """
  The tree: a dynamic supervisor for the `Nx.Serving` process (started once
  the weights are loaded), the loader itself, and Bandit.

  Empty unless the `:llm` backend is `:axon`, so the app can sit in the
  umbrella without doing anything while the editor runs on llama.cpp. Bandit
  is started last on purpose: it binds the port the editor talks to.
  """
  @spec child_specs() :: [Supervisor.child_spec() | {module(), term()}]
  def child_specs do
    if enabled?() do
      [
        {DynamicSupervisor, name: LlmServer.ServingSupervisor, strategy: :one_for_one},
        {LlmServer.Serving, []},
        {Bandit, bandit_options()}
      ]
    else
      []
    end
  end

  @doc """
  True when this app should serve. Driven by the `:llm` app's `:backend`, so
  one switch decides which backend runs and `LLM_BACKEND=axon` is the only
  thing a user sets.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:llm_server, :enabled, Application.get_env(:llm, :backend) == :axon)
  end

  defp bandit_options do
    [
      plug: LlmServer.Router,
      scheme: :http,
      ip: ip(),
      port: LlmServer.Config.port()
    ]
  end

  # Loopback only unless told otherwise: this serves an unauthenticated model
  # endpoint, so it has no business listening on a LAN by default.
  defp ip do
    host = LlmServer.Config.host()

    case host |> to_charlist() |> :inet.parse_address() do
      {:ok, address} ->
        address

      {:error, _reason} ->
        Logger.warning("Invalid :llm_server host #{inspect(host)}; binding 127.0.0.1")
        {127, 0, 0, 1}
    end
  end
end
