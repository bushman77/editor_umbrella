defmodule Llm.RetainedEvidence do
  @moduledoc """
  Per-investigation working set of complete lines from actual file tool results.
  Links are lexical leads. They do not create checkpoints or confer citation credit.
  """
  @stop ~w(the and for what does this that which before after type exact with from return
           both cite test line file version event true false nil assert step def defp ignore error apply next)
  @limit 384

  @spec new([binary()]) :: map()
  def new(plan) do
    q = Enum.join(plan, " ")
    nums = Regex.scan(~r/\b\d+\b/, q) |> List.flatten() |> MapSet.new()
    rejection = Regex.match?(~r/\b(reject\w*|ignore\w*|fail\w*|invalid|error)\b/i, q)
    %{rejection: rejection, terms: terms(q), numbers: nums, rows: %{}, selected: []}
  end

  @spec drop(map(), binary()) :: map()
  def drop(store, path) do
    %{store | rows: Map.reject(store.rows, fn {{p, _}, _} -> p == path end), selected: []}
  end

  @spec admit(map(), binary(), list()) :: map()
  def admit(store, path, rows) do
    if byte_size(path) > 400 do
      store
    else
      test = String.ends_with?(path, ["_test.exs", "_test.ex"]) or "test" in Path.split(path)

      updated =
        Enum.reduce(rows, store.rows, fn {raw, n}, acc ->
          line = String.trim(raw)
          key = {path, n}

          if byte_size(line) in 5..260 and
               not Regex.match?(~r/password|secret|api[_-]?key|bearer\s|token\s*[:=]/i, line) do
            score = 3 * MapSet.size(MapSet.intersection(terms(line), store.terms))

            numeric =
              Regex.scan(~r/\b\d+\b/, line)
              |> List.flatten()
              |> Enum.any?(&MapSet.member?(store.numbers, &1))

            names = for [_, name] <- Regex.scan(~r/(?:^|[^\w:]):([a-z_]\w{2,})\b/, line), do: name
            calls = for [_, name] <- Regex.scan(~r/\b([a-z_]\w{3,})\(/, line), do: name
            tags = (names ++ calls) |> Enum.reject(&(&1 in @stop)) |> Enum.uniq() |> Enum.take(6)
            negative = Regex.match?(~r/:ignore\b|:error\b|^refute /, line)
            score = score + if(numeric, do: 14, else: 0)

            score =
              if negative and test, do: score + if(store.rejection, do: 6, else: -8), else: score

            Map.put(acc, key, %{text: line, test: test, score: score, tags: tags})
          else
            Map.delete(acc, key)
          end
        end)

      ranked =
        for {{p, n} = key, row} <- updated do
          nearby = for offset <- [-1, 1], do: get_in(updated, [{p, n + offset}, :score]) || 0
          weight = row.score + div(Enum.max(nearby), 2) + if(row.tags == [], do: 0, else: 1)
          {key, row, weight}
        end

      kept =
        ranked
        |> Enum.group_by(fn {_, row, _} -> row.test end)
        |> Enum.flat_map(fn {_, items} ->
          items |> Enum.sort_by(fn {key, _, weight} -> {-weight, key} end) |> Enum.take(@limit)
        end)

      %{store | rows: Map.new(kept, fn {key, row, _} -> {key, row} end)}
    end
  end

  @spec select(map(), map()) :: map()
  def select(store, hashes) do
    rows =
      Map.filter(store.rows, fn {key, row} ->
        hashes[key] == :crypto.hash(:sha256, row.text)
      end)

    ranked =
      for {{p, n} = key, row} <- rows do
        neighbors = for offset <- [-1, 1], do: get_in(rows, [{p, n + offset}, :score]) || 0
        {key, row, row.score + div(Enum.max(neighbors), 2)}
      end
      |> Enum.sort_by(fn {key, _, score} -> {-score, key} end)

    tests =
      for {key, %{test: true} = row, score} <- ranked, tag <- row.tags, do: {tag, {key, score}}

    best = Enum.reduce(tests, %{}, fn {tag, item}, acc -> Map.put_new(acc, tag, item) end)

    pairs =
      for {key, %{test: false} = row, score} <- ranked,
          tag <- row.tags,
          {test, bonus} <- [best[tag]],
          score + bonus > 0 do
        {score + bonus, key, test}
      end
      |> Enum.sort_by(fn {score, key, test} -> {-score, key, test} end)
      |> Enum.uniq_by(fn {_, _, test} -> test end)
      |> Enum.take(3)

    paired =
      Enum.flat_map(pairs, fn {_, {p, n} = key, {t, i} = test} ->
        assertion = get_in(rows, [{t, i - 1}, :text]) || ""
        prior = if String.ends_with?(assertion, "="), do: [{t, i - 1}], else: []
        [key, test] ++ prior ++ [{p, n - 1}, {p, n + 1}]
      end)

    relevant = for {key, _, score} <- ranked, score > 0, do: key

    selected =
      (paired ++ relevant)
      |> Enum.uniq()
      |> Enum.filter(&Map.has_key?(rows, &1))
      |> Enum.take(12)
      |> Enum.map(fn {p, n} = key -> [p, n, rows[key].text] end)
      |> Enum.reduce_while({[], 0}, fn item, {acc, total} ->
        size = total + byte_size(Jason.encode!(item)) + 1
        if size <= 2400, do: {:cont, {[item | acc], size}}, else: {:halt, {acc, total}}
      end)
      |> elem(0)
      |> Enum.reverse()

    %{store | rows: rows, selected: selected}
  end

  defp terms(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.reject(&(byte_size(&1) < 3 or &1 in @stop))
    |> Enum.map(&String.trim_trailing(&1, "s"))
    |> MapSet.new()
  end
end
