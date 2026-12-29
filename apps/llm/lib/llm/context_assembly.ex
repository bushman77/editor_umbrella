defmodule Llm.ContextAssembly do
  @moduledoc "Token-budgeted selection of verified source chunks and discovery lines."

  @type candidate :: %{
          rows: [[String.t() | pos_integer()]],
          score: number(),
          objectives: [pos_integer()],
          source: term()
        }

  @doc "Selects whole chunks in relevance order, then individual discovery lines, under the model token budget."
  @spec assemble([candidate()], [[String.t() | pos_integer()]], non_neg_integer()) ::
          {[[term()]], map()}
  def assemble(chunks, lines, budget)
      when is_list(chunks) and is_list(lines) and is_integer(budget) do
    {unique_chunks, duplicate_count} = dedupe_chunks(chunks)
    ordered = objective_aware_order(unique_chunks)

    {selected, _remaining, _covered, used} =
      Enum.reduce(ordered, {[], max(budget, 0), MapSet.new(), 0}, fn candidate,
                                                                     {kept, left, covered, used} ->
        cost = rows_tokens(candidate.rows)

        if cost <= left and candidate.rows != [] do
          next_covered = Enum.reduce(candidate.objectives, covered, &MapSet.put(&2, &1))
          {[candidate | kept], left - cost, next_covered, used + cost}
        else
          # Keep scanning: a later, smaller relevant unit may still fit.
          {kept, left, covered, used}
        end
      end)

    selected_line_rows = selected |> Enum.reverse() |> Enum.flat_map(& &1.rows)
    selected_keys = MapSet.new(selected_line_rows, &row_key/1)

    {extra_rows, used, _seen} =
      Enum.reduce(lines, {[], used, selected_keys}, fn row, {kept, used, seen} ->
        cost = rows_tokens([row])
        key = row_key(row)

        cond do
          MapSet.member?(seen, key) -> {kept, used, seen}
          cost > max(budget - used, 0) -> {kept, used, seen}
          true -> {[row | kept], used + cost, MapSet.put(seen, key)}
        end
      end)

    rows = selected_line_rows ++ Enum.reverse(extra_rows)
    objective_ids = selected |> Enum.flat_map(& &1.objectives) |> Enum.uniq() |> Enum.sort()

    {rows,
     %{
       selected_chunks: length(selected),
       duplicate_chunks_removed: duplicate_count,
       evidence_tokens: used,
       objective_ids: objective_ids,
       candidates: length(chunks),
       budget_tokens: max(budget, 0)
     }}
  end

  @spec rows_tokens([[term()]]) :: non_neg_integer()
  def rows_tokens(rows) do
    rows
    |> Enum.map_join("\n", fn [path, line, text] -> "#{path}:#{line} #{text}" end)
    |> Llm.Budget.estimate_tokens()
  end

  defp dedupe_chunks(chunks) do
    Enum.reduce(chunks, {[], 0, MapSet.new()}, fn candidate, {kept, duplicates, seen} ->
      key = candidate_key(candidate)

      if MapSet.member?(seen, key) do
        {kept, duplicates + 1, seen}
      else
        {[candidate | kept], duplicates, MapSet.put(seen, key)}
      end
    end)
    |> then(fn {kept, duplicates, _seen} -> {Enum.reverse(kept), duplicates} end)
  end

  defp objective_aware_order(chunks) do
    chunks
    |> Enum.with_index()
    |> Enum.sort_by(fn {chunk, order} -> {-length(chunk.objectives), -chunk.score, order} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp candidate_key(candidate) do
    case candidate.rows do
      [[path, first, _] | _] -> {path, first, Enum.at(List.last(candidate.rows), 1)}
      _ -> {:empty, candidate.source}
    end
  end

  defp row_key([path, line, _]), do: {path, line}
end
