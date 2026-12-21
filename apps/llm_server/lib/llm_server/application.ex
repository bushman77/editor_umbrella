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
  umbrella doing nothing while the editor runs on llama.cpp. Bandit is started
  last on purpose: it binds the port the editor talks to.
  """
  @spec child_specs() :: [Supervisor.child_spec() | {module(), term()}]
  def child_specs do
    if enabled?() do
      [
        {DynamicSupervisor, name: LlmServer.ServingSupervisor, strategy: :one_for_one},
        {LlmServer.Serving, []}
      ] ++ bandit_child_specs()
    else
      []
    end
  end

  # Bandit raises on :eaddrinuse, which would take the whole umbrella down at
  # boot -- and the likeliest cause is a llama-server the user started by hand
  # on the same port. Record it and keep going, as `Llm.LlamaServer` does for
  # a missing executable: the editor still starts, and `Llm.AxonServer`
  # reports that something else holds the port.
  defp bandit_child_specs do
    port = LlmServer.Config.port()

    if port_in_use?(port) do
      Logger.error(
        "LlmServer did not start: #{LlmServer.Config.host()}:#{port} is already in use. " <>
          "If that is a llama-server you started yourself, stop it and restart the editor, " <>
          "or set a different :port in config :llm_server (and :llm, so the editor follows)."
      )

      []
    else
      [{Bandit, bandit_options()}]
    end
  end

  defp port_in_use?(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  @doc """
  True when this app should serve. Driven by the `:llm` app's `:backend`, so
  one config value decides which backend runs and the two can never both bind
  port 8000.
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
