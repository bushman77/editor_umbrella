defmodule Llm.SourceChunks do
  @moduledoc """
  Splits a file into retrieval chunks along its structure.

  For Elixir source with a `Llm.SourceAnalysis` result, each function is one
  chunk (its docs and spec through its last clause), each module gets a
  header chunk (moduledoc, aliases, attributes up to its first function),
  and any other non-blank lines are covered by line windows. Functions
  longer than `:max_symbol_lines` are split into overlapping parts that keep
  their symbol. Other files, and source that did not parse, are cut into
  overlapping line windows. Pure: no file access.
  """

  @default_window_lines 120
  @default_overlap 20
  @default_max_symbol_lines 160

  @type chunk :: %{
          start_line: pos_integer(),
          end_line: pos_integer(),
          content: String.t(),
          content_sha256: String.t(),
          strategy: String.t(),
          module: String.t() | nil,
          symbol: String.t() | nil
        }

  @type opts :: [
          window_lines: pos_integer(),
          overlap: non_neg_integer(),
          max_symbol_lines: pos_integer()
        ]

  @spec chunks(String.t(), Llm.SourceAnalysis.t() | nil, opts()) :: [chunk()]
  def chunks(content, analysis \\ nil, opts \\ []) when is_binary(content) do
    lines = content |> String.split("\n") |> List.to_tuple()

    ranges =
      case analysis do
        %{symbols: symbols, modules: modules} when symbols != [] or modules != [] ->
          structural_ranges(symbols, modules, tuple_size(lines), opts)

        _no_structure ->
          case Keyword.get(opts, :language) do
            language when is_binary(language) ->
              Llm.StructuralChunks.ranges(lines, language, opts)

            _ ->
              windows(1, tuple_size(lines), nil, nil, "line_window", opts)
          end
      end

    ranges
    |> Enum.flat_map(&materialize(&1, lines))
    |> Enum.sort_by(&{&1.start_line, &1.end_line})
  end

  # -- structure ----------------------------------------------------------------

  defp structural_ranges(symbols, modules, total, opts) do
    max_lines = Keyword.get(opts, :max_symbol_lines, @default_max_symbol_lines)

    units =
      for symbol <- symbols,
          symbol.kind not in ["callback", "macrocallback"],
          is_integer(symbol.start_line) and is_integer(symbol.end_line),
          do: %{
            start: symbol.start_line,
            stop: min(symbol.end_line, total),
            module: symbol.module,
            symbol: "#{symbol.name}/#{symbol.arity}"
          }

    unit_ranges =
      Enum.flat_map(units, fn unit ->
        if unit.stop - unit.start + 1 > max_lines,
          do: windows(unit.start, unit.stop, unit.module, unit.symbol, "symbol_part", opts),
          else: [Map.put(unit, :strategy, "symbol")]
      end)

    header_ranges = Enum.flat_map(modules, &header_range(&1, modules, units, total, opts))
    covered = coverage(unit_ranges ++ header_ranges)
    gap_ranges = gap_ranges(covered, total, opts)

    unit_ranges ++ header_ranges ++ gap_ranges
  end

  # From `defmodule` to just before the module's first function or nested
  # module; the whole module when it has neither.
  defp header_range(%{line: line, end_line: end_line} = module, modules, units, total, opts)
       when is_integer(line) do
    stop = min(end_line || total, total)

    inner_starts =
      Enum.map(units, & &1.start) ++
        for(other <- modules, other.name != module.name, is_integer(other.line), do: other.line)

    first_inner =
      inner_starts
      |> Enum.filter(&(&1 > line and &1 <= stop))
      |> Enum.min(fn -> nil end)

    header_stop = if first_inner, do: first_inner - 1, else: stop
    windows(line, header_stop, module.name, nil, "module_header", opts)
  end

  defp header_range(_module, _modules, _units, _total, _opts), do: []

  defp coverage(ranges) do
    Enum.reduce(ranges, MapSet.new(), fn range, set ->
      Enum.reduce(range.start..range.stop//1, set, &MapSet.put(&2, &1))
    end)
  end

  # Runs of lines no function or header covers (module attributes between
  # functions, types, code outside modules).
  defp gap_ranges(covered, total, opts) do
    1..total//1
    |> Enum.reject(&MapSet.member?(covered, &1))
    |> Enum.chunk_while(
      [],
      fn line, run ->
        case run do
          [previous | _] when line == previous + 1 -> {:cont, [line | run]}
          [] -> {:cont, [line]}
          _gap -> {:cont, Enum.reverse(run), [line]}
        end
      end,
      fn
        [] -> {:cont, []}
        run -> {:cont, Enum.reverse(run), []}
      end
    )
    |> Enum.flat_map(fn run ->
      windows(hd(run), List.last(run), nil, nil, "line_window", opts)
    end)
  end

  @doc false
  @spec windows(pos_integer(), integer(), String.t() | nil, String.t() | nil, String.t(), opts()) ::
          [map()]
  def windows(start, stop, _module, _symbol, _strategy, _opts) when stop < start, do: []

  def windows(start, stop, module, symbol, strategy, opts) do
    size = Keyword.get(opts, :window_lines, @default_window_lines)
    overlap = Keyword.get(opts, :overlap, @default_overlap)
    step = max(size - overlap, 1)

    start
    |> Stream.iterate(&(&1 + step))
    |> Enum.take_while(&(&1 <= stop))
    |> Enum.reduce_while([], fn first, acc ->
      last = min(first + size - 1, stop)
      range = %{start: first, stop: last, module: module, symbol: symbol, strategy: strategy}
      if last == stop, do: {:halt, [range | acc]}, else: {:cont, [range | acc]}
    end)
    |> Enum.reverse()
  end

  # -- content --------------------------------------------------------------------

  # Trims blank lines at both ends; drops ranges with nothing but blank lines
  # and `end`.
  defp materialize(range, lines) do
    indexed =
      for n <- range.start..range.stop//1, n <= tuple_size(lines), do: {n, elem(lines, n - 1)}

    trimmed = indexed |> drop_blank() |> Enum.reverse() |> drop_blank() |> Enum.reverse()

    meaningful? =
      Enum.any?(trimmed, fn {_n, text} -> String.trim(text) not in ["", "end"] end)

    if meaningful? do
      {first, _} = hd(trimmed)
      {last, _} = List.last(trimmed)
      content = Enum.map_join(trimmed, "\n", &elem(&1, 1))

      [
        %{
          start_line: first,
          end_line: last,
          content: content,
          content_sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
          strategy: range.strategy,
          module: range.module,
          symbol: range.symbol
        }
      ]
    else
      []
    end
  end

  defp drop_blank(indexed),
    do: Enum.drop_while(indexed, fn {_n, text} -> String.trim(text) == "" end)
end
