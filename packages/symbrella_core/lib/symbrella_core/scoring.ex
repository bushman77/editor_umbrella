# From bushman77/Symbrella, apps/brain/lib/brain/hippocampus/scoring.ex
defmodule SymbrellaCore.Scoring do
  @moduledoc "Set similarity and recency decay for Hippocampus recall."

  @doc """
  Jaccard similarity for two sets.
  """
  @spec jaccard(MapSet.t(), MapSet.t()) :: float()
  def jaccard(%MapSet{} = a, %MapSet{} = b) do
    ai = MapSet.size(MapSet.intersection(a, b))
    au = MapSet.size(a) + MapSet.size(b) - ai
    if au <= 0, do: 0.0, else: ai / au
  end

  @doc "Normalize the experimental relevance floor to a number in 0..1."
  @spec relevance_weight(term()) :: float()
  def relevance_weight(value) when is_number(value) and value >= 0 and value <= 1,
    do: value * 1.0

  def relevance_weight(_), do: 0.85

  @doc """
  Relevance-first score; recency modulates, never replaces, relevance.
  Weight 0 reproduces legacy decay; weight 1 ignores recency.
  """
  @spec relevance_first_score(number(), number(), number()) :: float()
  def relevance_first_score(relevance, decay, weight) do
    w = relevance_weight(weight)
    relevance * (w + (1.0 - w) * decay)
  end

  @doc """
  Exponential half-life decay factor.

  Returns `1.0` for non-positive ages; otherwise computes `0.5^(age_ms / half_life_ms)`.
  """
  @spec recency_factor(non_neg_integer(), pos_integer()) :: float()
  def recency_factor(age_ms, _half_life_ms) when age_ms <= 0, do: 1.0

  def recency_factor(age_ms, half_life_ms) when is_integer(half_life_ms) and half_life_ms > 0 do
    :math.pow(0.5, age_ms / half_life_ms)
  end
end
