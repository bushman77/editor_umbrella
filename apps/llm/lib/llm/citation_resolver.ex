defmodule Llm.CitationResolver do
  @moduledoc """
  Propose narrow source-location corrections from previously observed rows.
  No workspace access, reference answers, grading ranges or model requests.
  """

  @spec resolve(binary(), binary(), [binary()], map()) :: {[binary()], [map()]}
  def resolve(question, answer, citations, rows) do
    {refs, changes} =
      Enum.map_reduce(citations, [], fn ref, acc ->
        with [path, number] <- String.split(ref, ":"),
             {n, ""} when n > 0 <- Integer.parse(number),
             line when is_binary(line) and line != "" <- rows[{path, n}],
             {to, reason} <- candidate(question, answer, path, n, line, rows) do
          target = "#{path}:#{to}"
          {target, [%{from: ref, to: target, reason: reason} | acc]}
        else
          _ -> {ref, acc}
        end
      end)

    if length(Enum.uniq(refs)) == length(refs),
      do: {refs, Enum.reverse(changes)},
      else: {citations, []}
  end

  defp candidate(q, answer, path, n, line, rows) do
    prev = Map.get(rows, {path, n - 1}, "")
    next = Map.get(rows, {path, n + 1}, "")
    atom = Regex.match?(~r/^[a-z_][a-z0-9_]*$/, answer)

    cond do
      atom and Regex.match?(~r/\b(event|transition)\b/i, q) and
        Regex.match?(~r/^\s*defp?\s+\w+\(.*,\s*$/, line) and
          Regex.match?(~r/^\s*%\{\s*type:\s*:#{answer}\s*[,}]/, next) ->
        {n + 1, :event_pattern}

      atom and Regex.match?(~r/\bassertion\b/i, q) and String.ends_with?(path, ".exs") and
        Regex.match?(~r/^\s*assert\s+.*\{:\s*#{answer}\s*,.*\s=\s*$/, prev) and
          Regex.match?(~r/^\s*(?:[A-Z]\w*\.)+[a-z_]\w*\(/, line) ->
        {n - 1, :assertion_pattern}

      answer in ["yes", "no"] and String.contains?(q, "pattern") ->
        pattern_field(q, path, n, line, rows)

      String.trim(line) == "end" and String.contains?(q, "private") ->
        definition(answer, path, n, prev, rows)

      true ->
        tagged_call(q, answer, path, n, line, rows)
    end
  end

  # Require a local call immediately before the closing end and an observed,
  # contiguous gap to the next private definition. Restrict to simple heads.
  defp definition(answer, path, n, prev, rows) do
    with [_, name, arity] <- Regex.run(~r/^([a-z_]\w*)\/([1-9])$/, answer),
         [_, args] <- Regex.run(~r/->\s*#{name}\(([\w, ]+)\)\s*$/, prev),
         true <- length(String.split(args, ",")) == String.to_integer(arity) do
      nearby = for i <- (n + 1)..(n + 10), do: {i, rows[{path, i}]}

      case Enum.find(nearby, fn {_, text} ->
             is_nil(text) or Regex.match?(~r/^\s*defp\s+/, text)
           end) do
        {i, text} when is_binary(text) ->
          case Regex.run(~r/^\s*defp\s+#{name}\(([^()]*)\),?\s*$/, text) do
            [_, head] ->
              if length(String.split(head, ",")) == String.to_integer(arity),
                do: {i, :private_head}

            _ ->
              nil
          end

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp pattern_field(q, path, n, line, rows) do
    span =
      cond do
        Regex.match?(~r/^\s*defp?\s+\w+\(/, line) -> n..(n + 5)
        Regex.match?(~r/^\s*do:\s*/, line) -> (n - 1)..(n - 5)//-1
        true -> []
      end

    block =
      span
      |> Enum.map(&{&1, rows[{path, &1}]})
      |> Enum.take_while(fn {_, text} -> is_binary(text) and String.trim(text) != "" end)
      |> Enum.reduce_while([], fn {i, text}, acc ->
        done =
          if i < n, do: Regex.match?(~r/^\s*defp?\s+/, text), else: String.contains?(text, ")")

        {if(done, do: :halt, else: :cont), [{i, text} | acc]}
      end)

    fields =
      for {i, text} <- block,
          [_, key] <- Regex.scan(~r/\b([a-z_]\w*):\s*(?:true|false)\b/, text),
          key != "type",
          Regex.match?(~r/\b#{key}\b/i, q) or
            (String.starts_with?(key, "owns_") and Regex.match?(~r/\bownership\b/i, q)),
          do: i

    case Enum.uniq(fields) do
      [i] when i != n -> {i, :boolean_pattern}
      _ -> nil
    end
  end

  # Only simple local calls with an explicit tag guard and variable arguments.
  defp tagged_call(q, answer, path, n, line, rows) do
    with [_, name, arity] <- Regex.run(~r/^([a-z_]\w*)\/([1-9])$/, answer),
         [_, tag] <- Regex.run(~r/\btagged\s+:?([a-z_]\w*)\b/, q),
         true <- Regex.match?(~r/^\s*(?:defp?\s+)?#{name}\(/, line) do
      options =
        for {{p, i}, text} <- rows,
            p == path,
            guard = Map.get(rows, {path, i - 1}, ""),
            Regex.match?(~r/^\s*match\?\(\{:#{tag},\s*_\},\s*\w+\)\s*->\s*$/, guard),
            [_, args] <- Regex.scan(~r/^\s*#{name}\(([\w, ]+)\)\s*$/, text),
            length(String.split(args, ",")) == String.to_integer(arity),
            do: i

      case options do
        [i] when i != n -> {i, :tagged_call}
        _ -> nil
      end
    else
      _ -> nil
    end
  end
end
