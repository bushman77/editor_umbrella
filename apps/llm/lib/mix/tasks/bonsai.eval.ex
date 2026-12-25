defmodule Mix.Tasks.Bonsai.Eval do
  @shortdoc "Run the retrieval/e2e evaluation harness over the ground-truth question set"

  @moduledoc """
      mix bonsai.eval                                  # retrieval arm, all questions, no GPU needed
      mix bonsai.eval --arm e2e --limit 8              # first 8 questions through the real model
      mix bonsai.eval --arm retrieval --max-chars 8000
  """

  use Mix.Task

  @impl Mix.Task
  @spec run([String.t()]) :: any()
  def run(args) do
    Mix.Task.run("app.start")
    Application.put_env(:llm, :memory_enabled, false)

    {opts, _positional, _invalid} =
      OptionParser.parse(args,
        strict: [arm: :string, limit: :integer, workspace: :string, max_chars: :integer]
      )

    arm =
      case opts[:arm] || "retrieval" do
        "retrieval" -> :retrieval
        "e2e" -> :e2e
        other -> Mix.raise("Unknown arm #{inspect(other)} — use retrieval or e2e")
      end

    Llm.Eval.Harness.run(
      arm: arm,
      limit: opts[:limit],
      workspace: opts[:workspace],
      max_chars: opts[:max_chars]
    )

    unless opts[:keep_warm] do
      case Application.stop(:llm) do
        :ok -> Mix.shell().info("llm application stopped.")
        {:error, {:not_started, :llm}} -> :ok
        {:error, reason} -> Mix.shell().error("Shutdown failed: #{inspect(reason)}")
      end
    end
  end
end
