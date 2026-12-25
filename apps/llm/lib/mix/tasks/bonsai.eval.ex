defmodule Mix.Tasks.Bonsai.Eval do
  @shortdoc "Run the retrieval/e2e evaluation harness over the ground-truth question set"

  @moduledoc """
      mix bonsai.eval                                  # retrieval arm, all questions, no GPU needed
      mix bonsai.eval --arm e2e --limit 8              # first 8 questions through the real model
      mix bonsai.eval --arm e2e --model qwen3-4b       # pick the model for this run
      mix bonsai.eval --arm retrieval --max-chars 8000
      mix bonsai.eval --arm e2e --keep-warm            # leave llama-server up afterwards

  The retrieval arm needs no model, and since llama-server now starts only
  when a request needs it, running that arm no longer loads one.
  """

  use Mix.Task

  # Deliberately no @requirements: app.start must happen *after* argv is
  # parsed, or the model named by --model has already begun loading.
  @parser_opts [
    arm: :string,
    limit: :integer,
    workspace: :string,
    max_chars: :integer,
    model: :string,
    keep_warm: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: any()
  def run(args) do
    {opts, _positional, invalid} = OptionParser.parse(args, strict: @parser_opts)

    report_invalid(invalid)

    arm = arm(opts)

    Mix.Task.run("app.config")
    select_model(opts)

    Mix.Task.run("app.start")
    Application.put_env(:llm, :memory_enabled, false)

    try do
      Llm.Eval.Harness.run(
        arm: arm,
        limit: opts[:limit],
        workspace: opts[:workspace],
        max_chars: opts[:max_chars]
      )
    after
      unless opts[:keep_warm], do: stop_llm()
    end
  end

  defp arm(opts) do
    case opts[:arm] || "retrieval" do
      "retrieval" -> :retrieval
      "e2e" -> :e2e
      other -> Mix.raise("Unknown arm #{inspect(other)} — use retrieval or e2e")
    end
  end

  # See Mix.Tasks.Bonsai.Run.select_model/2 for why this is LLM_PROFILE.
  defp select_model(opts) do
    case opts[:model] do
      nil ->
        :ok

      name ->
        unless name in Llm.Profiles.names() do
          Mix.raise("""
          Unknown model profile #{inspect(name)}.

          Available profiles (config/llama.exs):
          #{Enum.map_join(Llm.Profiles.names(), "\n", &("  " <> &1))}
          """)
        end

        System.put_env("LLM_PROFILE", name)
        Mix.shell().info("Model: #{name}")
    end
  end

  defp stop_llm do
    case Application.stop(:llm) do
      :ok -> Mix.shell().info("llm application stopped (llama-server freed).")
      {:error, {:not_started, :llm}} -> :ok
      {:error, reason} -> Mix.shell().error("Shutdown failed: #{inspect(reason)}")
    end
  end

  defp report_invalid([]), do: :ok

  defp report_invalid(invalid) do
    names = Enum.map_join(invalid, ", ", fn {name, _value} -> name end)
    Mix.shell().error("Ignoring unknown options: #{names}")
  end
end
