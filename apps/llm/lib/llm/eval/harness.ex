defmodule Llm.Eval.Harness do
  @moduledoc """
  Evaluation harness for the agent's context pipeline.

  Arms:

    * `:retrieval` — no model. For each question, runs the same snippet
      retrieval the agent's first request uses and checks containment of the
      expected strings. Fast; run constantly.
    * `:e2e` — full `Llm.Agent.Runner` runs (GPU). Checks the final answer
      for the expected citations and records wall time.

  Results are appended as JSONL to priv/eval_results/ and summarized to the
  shell. Scoring v1 is containment; ranked recall@K and token accounting are
  recorded as pending upgrades.
  """

  alias Llm.Agent.Request
  alias Llm.Eval.Questions

  @default_max_chars 6_000
  @spec run(keyword()) :: :ok
  def run(opts) do
    arm = Keyword.get(opts, :arm, :retrieval)
    limit = Keyword.get(opts, :limit)
    root = Keyword.get(opts, :workspace) |> to_root()
    max_chars = Keyword.get(opts, :max_chars) || @default_max_chars

    questions = Questions.all() |> maybe_limit(limit)

    results =
      questions
      |> Enum.with_index(1)
      |> Enum.map(fn {question, i} ->
        Mix.shell().info("[#{i}/#{length(questions)}] #{question.id} (#{question.kind})")
        evaluate(arm, question, root, max_chars)
      end)

    report(arm, results, Application.get_env(:llm, :profile))
  end

  defp to_root(nil), do: File.cwd!()
  defp to_root(root), do: Path.expand(root)

  defp maybe_limit(questions, nil), do: questions
  defp maybe_limit(questions, n), do: Enum.take(questions, n)

  # -- Arms -------------------------------------------------------------------

  defp evaluate(:retrieval, question, root, max_chars) do
    {microseconds, outcome} =
      :timer.tc(fn ->
        Llm.Rag.snippet_context(root, nil, question.question,
          max_chars: max_chars,
          exclude_paths: []
        )
      end)

    ms = div(microseconds, 1_000)

    case outcome do
      {:ok, text} when is_binary(text) and text != "" ->
        score(question, text, ms, :retrieval)

      _other ->
        base_result(question, :retrieval, ms, %{hit?: false, reason: "no snippets"})
    end
  rescue
    e ->
      base_result(question, :retrieval, 0, %{
        hit?: false,
        reason: "raised: " <> Exception.message(e)
      })
  end

  defp evaluate(:e2e, question, root, _max_chars) do
    request = %Request{
      objective: question.question,
      workspace_root: root,
      policy: :read_only,
      conversation_id: nil,
      open_buffers: [],
      related_files: nil,
      related_overrides: %{}
    }

    {microseconds, outcome} = :timer.tc(fn -> Llm.Agent.Runner.run(request) end)
    ms = div(microseconds, 1_000)

    case outcome do
      {:ok, %{response: response}} when is_binary(response) ->
        score(question, response, ms, :e2e)
        |> Map.put(:answer_excerpt, excerpt(response))

      {:ok, %{response: response}} ->
        base_result(question, :e2e, ms, %{hit?: false, reason: "non-text response"})
        |> Map.put(:answer_excerpt, inspect(response, limit: 20))

      {:error, reason} ->
        base_result(question, :e2e, ms, %{hit?: false, reason: "error: " <> inspect(reason)})
    end
  end

  # -- Scoring ----------------------------------------------------------------

  defp score(question, text, ms, arm) do
    haystack = String.downcase(text)
    hits = Enum.filter(question.expect, &String.contains?(haystack, String.downcase(&1)))
    misses = question.expect -- hits

    hit? =
      cond do
        question.expect == [] ->
          nil

        question.kind == :relationship ->
          hits != [] and length(hits) >= div(length(question.expect), 2)

        true ->
          misses == []
      end

    %{
      id: question.id,
      kind: question.kind,
      arm: arm,
      hit?: hit?,
      hits: hits,
      misses: misses,
      evidence_chars: String.length(text),
      ms: ms,
      manual?: question.manual?,
      note: question.note
    }
    |> Map.put(:excerpt, if(arm == :retrieval, do: excerpt(text), else: nil))
  end

  defp base_result(question, arm, ms, extra) do
    %{
      id: question.id,
      kind: question.kind,
      arm: arm,
      hit?: false,
      hits: [],
      misses: question.expect,
      evidence_chars: 0,
      ms: ms,
      manual?: question.manual?,
      note: question.note,
      reason: Map.get(extra, :reason),
      excerpt: nil
    }
  end

  defp excerpt(text, take \\ 240) do
    text |> String.replace("\n", " ") |> String.slice(0, take)
  end

  # -- Reporting --------------------------------------------------------------

  defp report(arm, results, profile) do
    scored = Enum.reject(results, & &1.manual?)
    total = length(scored)
    hits = Enum.count(scored, & &1.hit?)
    avg_ms = if total == 0, do: 0, else: div(Enum.sum(Enum.map(scored, & &1.ms)), total)

    Mix.shell().info("""

    === EVAL SUMMARY (arm: #{arm}, profile: #{inspect(profile)}) ===
    scored: #{total}   hits: #{hits}   recall: #{pct(hits, total)}   avg_ms: #{avg_ms}
    """)

    Enum.each(results, fn r ->
      status = if r.manual?, do: "MANUAL", else: if(r.hit?, do: "HIT", else: "MISS")
      Mix.shell().info("#{status}  #{r.id}  (#{r.kind}, #{r.ms}ms, #{r.evidence_chars} chars)")

      if r[:reason], do: Mix.shell().info("      reason: #{r[:reason]}")

      if r[:misses] != [] and not r.manual?,
        do: Mix.shell().info("      missed: #{inspect(r[:misses])}")
    end)

    write_results(arm, results)
    :ok
  end

  defp pct(_, 0), do: "n/a"
  defp pct(hits, total), do: "#{Float.round(hits / total * 100, 1)}%"

  defp write_results(arm, results) do
    dir = Path.join("priv", "eval_results")
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{arm}-#{System.system_time(:second)}.jsonl")

    lines = Enum.map(results, &Jason.encode!/1)
    File.write!(path, Enum.join(lines, "\n") <> "\n")
    Mix.shell().info("Results written to #{path}")
  end
end
