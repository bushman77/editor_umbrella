defmodule SymbrellaCore.WorkingMemory do
  @moduledoc """
  Pure functions extracted from bushman77/Symbrella, apps/brain/lib/brain/working_memory.ex.
  Admission and storage are supplied by the caller.
  """
  @type wm_item :: %{
          optional(:id) => any(),
          optional(:source) => atom() | String.t() | nil,
          optional(:activation) => float(),
          optional(:score) => float(),
          optional(:ts) => non_neg_integer(),
          optional(:inserted_at) => non_neg_integer(),
          optional(:last_bump) => non_neg_integer(),
          optional(:payload) => map()
        }

  @type cfg :: %{merge_duplicates?: boolean()}

  @spec normalize(map(), non_neg_integer(), keyword()) :: wm_item()
  def normalize(%{} = cand, now_ms, opts \\ []) do
    raw =
      cand[:activation] ||
        cand[:activation_snapshot] ||
        cand[:score] ||
        0.0

    act = Keyword.get(opts, :activation, raw * 1.0)
    score = (cand[:score] || raw) * 1.0
    ts = now_ms

    base_reason =
      cand[:reason] ||
        cand["reason"] ||
        case cand[:payload] || cand["payload"] do
          %{} = inner -> inner[:reason] || inner["reason"]
          _ -> nil
        end

    reason = base_reason || infer_reason(cand)

    payload =
      case reason do
        nil -> cand
        r -> Map.put(cand, :reason, r)
      end

    src =
      cand[:source] ||
        cand["source"] ||
        Keyword.get(opts, :source) ||
        reason ||
        :unknown

    %{
      id:
        cand[:id] || cand["id"] ||
          cand[:chosen_id] || cand["chosen_id"] ||
          cand[:lemma] || cand["lemma"] ||
          cand[:word] || cand["word"] ||
          cand[:phrase] || cand["phrase"] ||
          Kernel.make_ref(),
      source: src,
      activation: clamp01(act),
      score: clamp01(score),
      ts: ts,
      inserted_at: now_ms,
      last_bump: now_ms,
      payload: payload
    }
  end

  @spec upsert([wm_item()], wm_item(), cfg()) :: [wm_item()]
  def upsert(wm, item, %{merge_duplicates?: true}) do
    case Enum.split_with(wm, &same_identity?(&1, item)) do
      {[], rest} ->
        [item | rest]

      {[existing | tail_dups], rest} ->
        merged = merge_items(existing, item)

        [merged | tail_dups ++ rest]
        |> Enum.reject(&(&1 != merged and same_identity?(&1, merged)))
    end
  end

  def upsert(wm, item, _cfg), do: [item | wm]

  @spec decay([wm_item()], non_neg_integer(), pos_integer()) :: [wm_item()]
  def decay(wm, now_ms, decay_ms) when is_integer(decay_ms) and decay_ms > 0 do
    Enum.map(wm, fn it ->
      ts =
        it[:last_bump] ||
          it[:inserted_at] ||
          it[:ts] ||
          now_ms

      age = now_ms - ts
      factor = :math.pow(0.5, age / decay_ms)

      base_activation = it[:activation] || it[:score] || 0.0
      activation = clamp01(base_activation * factor)

      it
      |> Map.put(:activation, activation)
      |> Map.put_new(:ts, ts)
      |> Map.put_new(:inserted_at, ts)
      |> Map.put(:last_bump, ts)
    end)
  end

  def decay(wm, _now, _decay_ms), do: wm

  @spec trim([wm_item()], pos_integer()) :: [wm_item()]
  def trim(wm, cap) when is_integer(cap) and cap > 0, do: Enum.take(wm, cap)
  def trim(wm, _), do: wm

  defp infer_reason(cand) do
    id = cand[:id] || cand["id"] || ""
    lemma = cand[:lemma] || cand["lemma"] || cand[:word] || cand["word"] || ""
    source = cand[:source] || cand["source"] || nil

    id_down = if is_binary(id), do: String.downcase(id), else: ""
    lemma_down = if is_binary(lemma), do: String.downcase(lemma), else: ""

    source_down =
      cond do
        is_binary(source) -> String.downcase(source)
        is_atom(source) -> source |> Atom.to_string() |> String.downcase()
        true -> ""
      end

    cond do
      source_down == "curiosity" -> :curiosity
      String.starts_with?(id_down, "curiosity|probe|") -> :curiosity
      String.starts_with?(id_down, "probe|") and lemma_down == "probe" -> :curiosity
      lemma_down == "curiosity" -> :curiosity
      true -> nil
    end
  end

  defp merge_items(existing, item) do
    ts_existing = existing[:ts] || existing[:last_bump] || existing[:inserted_at] || 0
    ts_item = item[:ts] || item[:last_bump] || item[:inserted_at] || 0
    ts = max(ts_existing, ts_item)

    last_bump_existing = existing[:last_bump] || ts_existing
    last_bump_item = item[:last_bump] || ts_item

    existing
    |> Map.put(:activation, max(existing[:activation] || 0.0, item[:activation] || 0.0))
    |> Map.put(:score, max(existing[:score] || 0.0, item[:score] || 0.0))
    |> Map.put(:ts, ts)
    |> Map.put(:inserted_at, existing[:inserted_at] || item[:inserted_at] || ts)
    |> Map.put(:last_bump, max(last_bump_existing, last_bump_item))
    |> Map.put(:payload, Map.merge(existing[:payload] || %{}, item[:payload] || %{}))
  end

  defp same_identity?(a, b), do: a.id == b.id
  defp clamp01(x) when is_number(x), do: x |> max(0.0) |> min(1.0)
end
