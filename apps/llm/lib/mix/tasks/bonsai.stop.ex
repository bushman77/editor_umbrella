defmodule Mix.Tasks.Bonsai.Stop do
  @shortdoc "Stop the llama-server managed by the llm app"

  @moduledoc """
  Gracefully stops the llm application. Stopping the application — not the
  child process — is what prevents the supervisor from restarting
  llama-server; every child receives :shutdown and terminate/2 kills the
  process and frees VRAM.

      mix bonsai.stop
  """

  use Mix.Task

  @impl Mix.Task
  @spec run([String.t()]) :: any()
  def run(_args) do
    Mix.Task.run("app.start")

    case Application.stop(:llm) do
      :ok -> Mix.shell().info("llm application stopped (llama-server freed).")
      {:error, {:not_started, :llm}} -> Mix.shell().info("llm application was not running.")
      {:error, reason} -> Mix.shell().error("Stop failed: #{inspect(reason)}")
    end
  end
end
