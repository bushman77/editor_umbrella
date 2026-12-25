defmodule Llm.Memory.Scoring do
  @moduledoc """
  Pure ranking for memory recall: term overlap with the question, weighted
  by exponential half-life decay. No I/O, no processes — directly testable.

  The decay constant (14 days) is a placeholder, not a claim about cognitive
  timing; it exists so recent work outranks old work deterministically.
  """

  alias Llm.Memory.Episode

  @half_life_days 14

  @spec rank([Episode.t()], String.t()) :: [Episode.t()]
  def rank(episodes, question, now \\ DateTime.utc_now()) do
    terms = relevant_terms(question)

    episodes
    |> Enum.map(&{score(&1, terms, now), &1})
    |> Enum.filter(fn {score, _} -> score > 0.0 end)
    |> Enum.sort_by(fn {score, episode} -> {score, episode.recorded_at} end, :desc)
    |> Enum.map(&elem(&1, 1))
  end

  @spec score(Episode.t(), MapSet.t(), DateTime.t()) :: float()
  def score(%Episode{} = episode, terms, now) do
    episode_terms = relevant_terms(episode.objective)

    overlap =
      MapSet.size(MapSet.intersection(terms, episode_terms)) / max(MapSet.size(terms), 1)

    overlap * decay(episode.recorded_at, now)
  end

  @spec decay(DateTime.t(), DateTime.t()) :: float()
  def decay(recorded_at, now) do
    days = max(DateTime.diff(now, recorded_at, :second) / 86_400.0, 0.0)
    :math.pow(0.5, days / @half_life_days)
  end

  @spec relevant_terms(String.t()) :: MapSet.t(String.t())
  def relevant_terms(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_\/\.]+/, " ")
    |> String.split()
    |> Enum.flat_map(&expand_identifier/1)
    |> Enum.reject(&(String.length(&1) < 3 or stopword?(&1)))
    |> MapSet.new()
  end

  # A question saying just "journal" must match an episode about
  # "Llm.Memory.Journal": keep the whole identifier AND its dot/underscore
  # parts, mirroring TermRetrieval's snake-part handling.
  defp expand_identifier(token) do
    [token | String.split(token, [".", "_"])]
  end

  defp stopword?(word) do
    word in ~w(the and for with that this from what how does was were you your into when which its are not can will have has been)
  end
end
