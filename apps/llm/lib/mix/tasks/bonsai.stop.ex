defmodule Mix.Tasks.Bonsai.Stop do
  @shortdoc "Stop the llama-server managed by the llm app"

  @moduledoc """
  Gracefully stops the llm application. Stopping the application — not the
  child process — is what prevents the supervisor from restarting
  llama-server; every child receives :shutdown and terminate/2 kills the
  process and frees VRAM.

      mix bonsai.stop

  It can only stop a server *this* BEAM started, which is what
  `Llm.LlamaServer.stop_owned/1` means by owned. A server launched by
  `mix phx.server` belongs to that OS process and outlives this one, so if
  something is still listening afterwards this task says so rather than
  reporting a stop it did not perform.
  """

  use Mix.Task

  @impl Mix.Task
  @spec run(_args :: [String.t()]) :: any()
  def run(_args) do
    Mix.Task.run("app.start")

    case Application.stop(:llm) do
      :ok -> Mix.shell().info("llm application stopped.")
      {:error, {:not_started, :llm}} -> Mix.shell().info("llm application was not running.")
      {:error, reason} -> Mix.shell().error("Stop failed: #{inspect(reason)}")
    end

    report_remaining()
  end

  defp report_remaining do
    if Llm.LlamaServer.running?() do
      Mix.shell().error("""

      Something is still accepting connections on the llama-server port.
      This task can only stop a server started by the same BEAM, so a server
      started by `mix phx.server` (or by hand) has to be stopped where it was
      started — quit that process, or use the editor's restart control.
      """)
    else
      Mix.shell().info("llama-server port is free.")
    end
  end
end
