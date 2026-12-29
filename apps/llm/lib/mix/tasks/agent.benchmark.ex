defmodule Mix.Tasks.Agent.Benchmark do
  use Mix.Task
  @shortdoc "Check or run the pinned SpaceNova Groundside benchmark"
  @moduledoc """
  mix agent.benchmark --suite spacenova
  mix agent.benchmark --live --question groundside_008
  mix agent.benchmark --live --all --limit-cents 25

  Default mode validates fixtures and scoring offline. --workspace compares
  the three local files only. Live inference uses isolated copies of the
  pinned sources, never the working checkout.
  """
  alias Llm.Evaluation.{Groundside, Probe}

  @impl true
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          live: :boolean,
          all: :boolean,
          question: :string,
          suite: :string,
          workspace: :string,
          limit_cents: :integer,
          output: :string
        ]
      )

    unless rest == [] and opts[:suite] in [nil, "spacenova"],
      do: Mix.raise("Expected --suite spacenova")

    if opts[:all] && opts[:question], do: Mix.raise("Choose --all or --question")
    cents = Keyword.get(opts, :limit_cents, 25)
    if cents <= 0, do: Mix.raise("--limit-cents must be positive")
    Mix.Task.run("app.config")
    {files, cases} = Groundside.load!()
    selected = Enum.filter(cases, fn q -> opts[:question] in [nil, q["id"]] end)
    if selected == [], do: Mix.raise("Unknown question")
    Groundside.check!(files, cases)

    Mix.shell().info(
      "Groundside v1.2 self-check OK: 25 questions + 5 controls. No model score yet."
    )

    if opts[:workspace] do
      for {path, status} <- Groundside.drift(Path.expand(opts[:workspace])) do
        Mix.shell().info("#{status}  #{path}")
      end
    end

    if opts[:live] do
      unless opts[:all] || opts[:question], do: Mix.raise("Specify --question ID or --all")
      Mix.Task.run("app.start")
      unless Llm.enabled?(), do: Mix.raise("Enable LLM inference before a live run")
      run_live(files, selected, cents / 100, opts)
    else
      Enum.each(selected, fn q ->
        Mix.shell().info("#{q["id"]} [#{q["group"]}] #{Groundside.question(q)}")
      end)
    end
  end

  defp run_live(files, selected, limit, opts) do
    path = Path.expand(opts[:output] || "groundside-#{System.system_time(:millisecond)}.json")
    File.write!(path, "{}", [:exclusive])

    model =
      if Llm.backend() == :venice,
        do: Application.get_env(:llm, :venice_model),
        else: Llm.Profiles.current()

    meta = %{
      suite: "groundside-v1.2",
      backend: Llm.backend(),
      model: model,
      planned: length(selected),
      symbrella: System.get_env("VENICE_SYMBRELLA") == "1",
      evidence: System.get_env("VENICE_EVIDENCE") != "0",
      limit_usd: limit
    }

    Mix.shell().info("Report: #{path}")

    rows =
      Enum.reduce_while(selected, [], fn q, rows ->
        spent = Enum.sum(Enum.map(rows, & &1.usd))
        row = Probe.run(files, q, limit - spent)
        next = rows ++ [row]
        totals = Groundside.summary(next)

        report =
          Map.merge(meta, %{
            results: next,
            summary: totals,
            assisted_passed: Enum.count(next, & &1.assisted.passed)
          })

        File.write!(path, Jason.encode!(report, pretty: true))

        Mix.shell().info(
          "#{row.id} status=#{row.status} correct=#{row.correct} cited=#{row.cited} passed=#{row.passed}"
        )

        if row.status == :answered and not row.cited do
          Mix.shell().info(
            "Missing evidence [file, first, last]: #{inspect(row.missing_groups)}. Rejected citations: #{inspect(row.rejected_citations)}"
          )
        end

        cond do
          row.status != :answered ->
            Mix.shell().error(
              "Stopping at first unscorable result. Inspect response_shape and observed_lines in the report."
            )

            {:halt, next}

          Llm.backend() == :venice and (not row.priced or totals.reported_usd >= limit) ->
            Mix.shell().info("Stopping after cost threshold or missing pricing.")
            {:halt, next}

          true ->
            {:cont, next}
        end
      end)

    summary = Groundside.summary(rows)
    Mix.shell().info(Jason.encode!(summary, pretty: true))

    Mix.shell().info(
      "Assisted passes: #{Enum.count(rows, & &1.assisted.passed)}/#{length(rows)}. Exit status uses raw score."
    )

    if summary.passed != length(selected),
      do: Mix.raise("Benchmark incomplete or failed. See #{path}")

    :ok
  end
end
