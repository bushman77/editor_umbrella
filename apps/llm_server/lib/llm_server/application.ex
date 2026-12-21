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
    cond do
      not enabled?() ->
        []

      port_in_use?(LlmServer.Config.port()) ->
        warn_port_in_use()
        []

      true ->
        [
          {DynamicSupervisor, name: LlmServer.ServingSupervisor, strategy: :one_for_one},
          {LlmServer.Serving, []},
          {Bandit, bandit_options()}
        ]
    end
  end

  # Bandit raises on :eaddrinuse, which would take the whole umbrella down at
  # boot -- and the likeliest cause is a llama-server the user started by hand
  # on the same port. Record it and keep going, as `Llm.LlamaServer` does for a
  # missing executable, so the editor still starts.
  #
  # Nothing at all is started in that case, the loader included. With no
  # listener there is no /health for the loader's status to reach, so loading
  # would spend minutes compiling an XLA executable and gigabytes of VRAM that
  # no request can ever use -- and on one GPU it would be competing for that
  # VRAM with the very llama-server holding the port. `Llm.AxonServer` reports
  # the conflict to the editor instead: it requires /health to name a model, so
  # a llama-server answering there reads as a foreign server, not as ready.
  defp warn_port_in_use do
    Logger.error(
      "LlmServer did not start: #{LlmServer.Config.host()}:#{LlmServer.Config.port()} is " <>
        "already in use, so neither the model nor the web server was started. If that is a " <>
        "llama-server you started yourself, stop it and restart the editor -- on a single GPU " <>
        "it is also holding the VRAM this backend needs. Otherwise set a different :port in " <>
        "config :llm_server (and :llm, so the editor follows)."
    )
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
