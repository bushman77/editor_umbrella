defmodule Llm.Evaluation.Replay do
  @moduledoc "Offline citation experiments on fixed responses. Never infer an answer or read a project."
  alias Llm.Evaluation.Groundside

  @spec rows(map()) :: map()
  def rows(files) do
    for {path, text} <- files,
        {line, i} <- Enum.with_index(String.split(text, "\n"), 1),
        into: %{},
        do: {{path, i}, line}
  end

  @spec capture(map(), map()) :: map()
  def capture(files, observed) do
    source = rows(files)

    unless Enum.all?(observed, fn {key, text} -> Map.fetch(source, key) == {:ok, text} end) do
      raise ArgumentError, "observations differ from pinned source"
    end

    %{
      digest: digest(source),
      lines: observed |> Map.keys() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    }
  end

  defp digest(source) do
    :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(source))) |> Base.encode16()
  end

  @spec run(map(), [map()], map(), boolean()) :: map()
  def run(files, cases, report, simulate) do
    by_id = Map.new(cases, &{&1["id"], &1})

    results =
      for row <- report["results"] do
        q = Map.fetch!(by_id, row["id"])
        source = rows(Groundside.materialize(files, q))

        observed =
          if simulate do
            source
          else
            data = row["replay"]

            unless is_map(data) and data["digest"] == digest(source),
              do:
                raise(
                  ArgumentError,
                  "Missing replay data or changed fixture. Use --simulate only for full-source experiments."
                )

            for {p, numbers} <- data["lines"],
                i <- numbers,
                into: %{},
                do: {{p, i}, Map.fetch!(source, {p, i})}
          end

        resolve(row, q, observed)
      end

    %{
      mode:
        if(simulate,
          do: "FULL FIXTURE SIMULATION - NOT AN OBSERVED SCORE",
          else: "observed replay"
        ),
      attempted: length(results),
      original_passed: Enum.count(results, & &1.original),
      candidate_passed: Enum.count(results, & &1.passed),
      regressions: for(r <- results, r.original and not r.passed, do: r.id),
      review: Enum.filter(results, &(&1.changes != [] or not &1.passed))
    }
  end

  defp resolve(%{"status" => "answered"} = row, q, observed) do
    {refs, changes} =
      Llm.CitationResolver.resolve(q["prompt"], row["answer"], row["citations"], observed)

    seen = MapSet.new(Map.keys(observed), fn {p, i} -> "#{p}:#{i}" end)
    text = "ANSWER #{row["answer"]}\nCITE #{Enum.join(refs, " ")}"
    grade = Groundside.grade(q, text, seen)

    %{
      id: row["id"],
      original: row["passed"],
      passed: row["correct"] and grade.cited,
      changes: changes
    }
  end

  defp resolve(row, _, _),
    do: %{id: row["id"], original: row["passed"], passed: false, changes: []}
end
