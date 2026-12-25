defmodule Llm.Memory.ScoringTest do
  use ExUnit.Case, async: true

  alias Llm.Memory.{Episode, Scoring}

  defp episode(days_ago, objective) do
    %Episode{
      id: "e#{days_ago}-#{objective}",
      workspace_root: "/w",
      objective: objective,
      outcome: :answered,
      recorded_at: DateTime.add(DateTime.utc_now(), -days_ago * 86_400)
    }
  end

  test "recent overlapping episode outranks an identical older one" do
    now = DateTime.utc_now()
    terms = Scoring.relevant_terms("fix the tool loop budget")
    recent = Scoring.score(episode(0, "fix the tool loop budget"), terms, now)
    old = Scoring.score(episode(60, "fix the tool loop budget"), terms, now)

    assert recent > old
    assert_in_delta Scoring.decay(now, now), 1.0, 0.001
    assert_in_delta Scoring.decay(DateTime.add(now, -14 * 86_400), now), 0.5, 0.001
  end

  test "rank keeps only overlapping episodes, best first" do
    episodes = [episode(0, "camera pipeline redesign"), episode(0, "fix the tool loop budget")]

    assert [%{objective: "fix the tool loop budget"}] =
             Scoring.rank(episodes, "what changed in the tool loop budget?")
  end

  test "stopwords and short tokens are not terms" do
    refute MapSet.member?(Scoring.relevant_terms("how does the the it fix"), "how")
    assert MapSet.member?(Scoring.relevant_terms("tool_loop"), "tool_loop")
  end
end
