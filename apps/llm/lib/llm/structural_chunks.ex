defmodule Llm.StructuralChunks do
  @moduledoc "Lightweight source-unit candidates for non-Elixir code chunking."

  @spec ranges(tuple(), String.t(), keyword()) :: [map()]
  def ranges(lines, language, opts) when is_tuple(lines) and is_binary(language) do
    total = tuple_size(lines)

    units =
      case language do
        "python" ->
          python_units(lines)

        language
        when language in ["csharp", "javascript", "typescript", "rust", "go", "java", "c", "cpp"] ->
          brace_units(lines, language)

        _ ->
          []
      end

    unit_ranges =
      Enum.flat_map(units, fn unit ->
        if unit.stop - unit.start + 1 > Keyword.get(opts, :max_symbol_lines, 160),
          do:
            Llm.SourceChunks.windows(unit.start, unit.stop, nil, unit.symbol, "symbol_part", opts),
          else: [Map.put(unit, :strategy, "lexical_symbol")]
      end)

    covered =
      Enum.reduce(unit_ranges, MapSet.new(), fn range, acc ->
        Enum.reduce(range.start..range.stop, acc, &MapSet.put(&2, &1))
      end)

    gaps =
      1..total
      |> Enum.reject(&MapSet.member?(covered, &1))
      |> contiguous_ranges()

    unit_ranges ++
      Enum.flat_map(gaps, fn {first, last} ->
        Llm.SourceChunks.windows(first, last, nil, nil, "line_window", opts)
      end)
  end

  defp python_units(lines) do
    for number <- 1..tuple_size(lines),
        line = elem(lines, number - 1),
        [_, name] <- Regex.run(~r/^\s*(?:async\s+)?(?:def|class)\s+([A-Za-z_]\w*)/, line),
        do: python_unit(lines, number, name)
  end

  defp python_unit(lines, first, name) do
    base_indent = indent(elem(lines, first - 1))

    last =
      if first == tuple_size(lines) do
        first
      else
        (first + 1)..tuple_size(lines)
        |> Enum.reduce_while(tuple_size(lines), fn number, _ ->
          line = elem(lines, number - 1)

          if String.trim(line) != "" and indent(line) <= base_indent,
            do: {:halt, number - 1},
            else: {:cont, tuple_size(lines)}
        end)
      end

    %{start: first, stop: max(first, last), module: nil, symbol: name}
  end

  defp brace_units(lines, language) do
    for number <- 1..tuple_size(lines),
        line = elem(lines, number - 1),
        declaration_match = declaration(line, language),
        [_, name] <- [declaration_match || []],
        name not in ~w(if for foreach while switch catch using lock return throw),
        do: %{start: number, stop: brace_end(lines, number), module: nil, symbol: name}
  end

  defp declaration(line, "rust"),
    do: Regex.run(~r/^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?fn\s+([A-Za-z_]\w*)\s*\(/, line)

  defp declaration(line, "go"),
    do: Regex.run(~r/^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)\s*\(/, line)

  defp declaration(line, language) when language in ["javascript", "typescript"] do
    case Regex.run(
           ~r/^\s*(?:(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+)([A-Za-z_$][\w$]*)\s*\(/,
           line
         ) do
      [_, name] ->
        ["", name]

      _ ->
        Regex.run(
          ~r/^\s*(?:(?:public|private|protected|static|async|override)\s+)*([A-Za-z_$][\w$]*)\s*\([^;]*\)\s*\{/,
          line
        )
    end
  end

  defp declaration(line, _language) do
    Regex.run(
      ~r/^\s*(?:(?:public|private|protected|internal|static|virtual|override|async|sealed|partial|extern|inline|pub)\s+)*(?:[\w:<>,.?\[\]*&]+\s+)+([A-Za-z_]\w*)\s*\([^;]*\)\s*(?:\{|=>)?\s*$/,
      line
    )
  end

  defp brace_end(lines, first) do
    total = tuple_size(lines)

    Enum.reduce_while(first..total, {0, false, first}, fn number, {depth, opened, _} ->
      line = elem(lines, number - 1) |> strip_literals()
      opens = length(Regex.scan(~r/\{/, line))
      closes = length(Regex.scan(~r/\}/, line))
      opened = opened or opens > 0
      depth = max(depth + opens - closes, 0)

      cond do
        opened and depth == 0 -> {:halt, number}
        not opened and String.contains?(line, ";") -> {:halt, number}
        true -> {:cont, {depth, opened, number}}
      end
    end)
    |> case do
      stop when is_integer(stop) -> stop
      {_depth, _opened, last} -> last
    end
  end

  defp strip_literals(line) do
    line
    |> String.replace(~r/"(?:\\.|[^"\\])*"/, "")
    |> String.replace(~r/'(?:\\.|[^'\\])*'/, "")
    |> String.replace(~r{//.*$}, "")
  end

  defp indent(line),
    do: line |> String.graphemes() |> Enum.take_while(&(&1 in [" ", "\t"])) |> length()

  defp contiguous_ranges(numbers) do
    numbers
    |> Enum.reduce([], fn number, acc ->
      case acc do
        [{first, last} | rest] when number == last + 1 -> [{first, number} | rest]
        _ -> [{number, number} | acc]
      end
    end)
    |> Enum.reverse()
  end
end
