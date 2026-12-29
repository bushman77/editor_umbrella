defmodule Llm.HybridSearch do
  @moduledoc "Deterministic keyword, identifier, and semantic ranking over verified source chunks."

  @rrf_constant 60

  @doc "Ranks caller-supplied chunks. Embeddings are optional; lexical results remain available offline."
  @spec search(String.t(), [map()], keyword()) :: {:ok, [map()], map()}
  def search(query, chunks, opts \\ []) when is_binary(query) and is_list(chunks) do
    embed = Keyword.get(opts, :embed, &Llm.Embeddings.embed/1)
    k = Keyword.get(opts, :limit, 20)
    model_identity = Keyword.get(opts, :embedding_model_identity)
    {query_vector, semantic_error} = query_vector(query, embed, opts)

    keyword_ranked =
      chunks
      |> Enum.map(&{&1, lexical_score(query, &1)})
      |> Enum.filter(fn {_chunk, score} -> score > 0 end)
      |> Enum.sort_by(fn {chunk, score} -> {-score, source_key(chunk)} end)
      |> Enum.map(&elem(&1, 0))

    semantic_ranked =
      if query_vector do
        chunks
        |> Enum.filter(fn chunk ->
          is_nil(model_identity) or field(chunk, :embedding_model) == model_identity
        end)
        |> Enum.map(&{&1, semantic_score(query_vector, &1)})
        |> Enum.filter(fn {_chunk, score} -> is_number(score) end)
        |> Enum.sort_by(fn {chunk, score} -> {-score, source_key(chunk)} end)
        |> Enum.map(&elem(&1, 0))
      else
        []
      end

    ranked = fuse(keyword_ranked, semantic_ranked, query, chunks) |> Enum.take(k)

    stats = %{
      keyword_matches: length(keyword_ranked),
      semantic_matches: length(semantic_ranked),
      semantic_error: semantic_error,
      candidates: length(chunks),
      selected: length(ranked)
    }

    {:ok, ranked, stats}
  end

  @doc "Reciprocal rank fusion with an exact identifier/string priority and stable provenance tie-breaks."
  @spec fuse([map()], [map()], String.t(), [map()]) :: [map()]
  def fuse(keyword_ranked, semantic_ranked, query, chunks) do
    exact = normalize_term(query)
    keyword_positions = positions(keyword_ranked)
    semantic_positions = positions(semantic_ranked)

    chunks
    |> Enum.uniq_by(&source_key/1)
    |> Enum.map(fn chunk ->
      key = source_key(chunk)
      lexical = rrf(Map.get(keyword_positions, key))
      semantic = rrf(Map.get(semantic_positions, key))
      exact_bonus = if exact != "" and exact_match?(exact, chunk), do: 10.0, else: 0.0
      score = lexical + semantic + exact_bonus

      Map.put(chunk, :retrieval, %{
        score: score,
        keyword_rank: Map.get(keyword_positions, key),
        semantic_rank: Map.get(semantic_positions, key),
        exact_match: exact_bonus > 0
      })
    end)
    |> Enum.sort_by(fn chunk -> {-chunk.retrieval.score, source_key(chunk)} end)
  end

  defp query_vector(query, embed, opts) do
    result =
      case embed do
        fun when is_function(fun, 1) -> fun.([query])
        fun when is_function(fun, 2) -> fun.([query], opts)
        _ -> {:error, :invalid_embedding_provider}
      end

    case result do
      {:ok, [vector]} when is_list(vector) -> {vector, nil}
      {:error, reason} -> {nil, reason}
      _ -> {nil, :invalid_embedding_response}
    end
  rescue
    _ -> {nil, :embedding_provider_failed}
  end

  defp lexical_score(query, chunk) do
    q = normalize_term(query)

    text =
      normalize_term(
        [field(chunk, :path) || "", field(chunk, :symbol) || "", field(chunk, :content) || ""]
        |> Enum.join(" ")
      )

    terms = String.split(q, ~r/[^\p{L}\p{N}_]+/u, trim: true) |> Enum.uniq()
    substring = if q != "" and String.contains?(text, q), do: 6, else: 0
    term_score = Enum.count(terms, &String.contains?(text, &1))

    identifier_score =
      Enum.count(terms, fn term ->
        String.contains?(normalize_term(field(chunk, :symbol) || ""), term)
      end) * 3

    substring + term_score + identifier_score
  end

  defp semantic_score(query_vector, chunk) do
    vector = field(chunk, :embedding) |> embedding_values()

    if is_list(vector) and length(vector) == length(query_vector) and
         Enum.all?(vector, &is_number/1) do
      Enum.zip(query_vector, vector) |> Enum.reduce(0.0, fn {a, b}, sum -> sum + a * b end)
    end
  end

  defp exact_match?(query, chunk) do
    text =
      normalize_term(
        [field(chunk, :path) || "", field(chunk, :symbol) || "", field(chunk, :content) || ""]
        |> Enum.join(" ")
      )

    String.contains?(text, query)
  end

  defp positions(rows),
    do: rows |> Enum.with_index(1) |> Map.new(fn {chunk, rank} -> {source_key(chunk), rank} end)

  defp rrf(nil), do: 0.0
  defp rrf(rank), do: 1 / (@rrf_constant + rank)

  defp source_key(chunk),
    do:
      {field(chunk, :path), field(chunk, :start_line), field(chunk, :end_line),
       field(chunk, :content_sha256, field(chunk, :sha256))}

  defp normalize_term(value), do: value |> String.downcase() |> String.trim()
  defp field(map, key, default \\ nil), do: Map.get(map, key, default)

  defp embedding_values(%{"values" => vector}) when is_list(vector), do: vector
  defp embedding_values(%{values: vector}) when is_list(vector), do: vector
  defp embedding_values(vector), do: vector
end
