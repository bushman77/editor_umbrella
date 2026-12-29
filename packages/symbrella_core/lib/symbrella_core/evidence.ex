defmodule SymbrellaCore.Evidence do
  @moduledoc """
  Per-investigation source evidence. A verified item is a syntactic observation
  in a complete source file, never a conclusion about execution or persistence.
  """
  @limit 1200
  @file_limit 200_000
  @max_files 16

  @spec new([binary()]) :: map()
  def new(plan) do
    objectives = Enum.with_index(plan, 1) |> Enum.map(fn {q, id} -> {id, terms(q)} end)
    %{objectives: objectives, files: %{}, facts: %{}, index: %{}, stale: [], observed: 0, revision: 0}
  end

  @doc "Ingest only results already returned by the read-only tool router."
  @spec ingest(map() | nil, binary(), term()) :: map() | nil
  def ingest(nil, _, _), do: nil

  def ingest(e, name, %{"content" => text, "path" => p, "start_line" => first} = page)
      when name in ["editor_read_file", "editor_read_symbol"] and is_binary(text) and
             is_binary(p) and is_integer(first) and first > 0 do
    if String.ends_with?(p, [".ex", ".exs"]) do
      read(e, p, first, text, page)
    else
      e
    end
  end

  def ingest(e, "editor_find_symbol", %{"symbols" => symbols}) when is_list(symbols) do
    Enum.reduce(symbols, e, fn
      %{"path" => p, "name" => name} = hit, acc when is_binary(p) and is_binary(name) ->
        case hit["def_line"] || hit["start_line"] do
          n when is_integer(n) and n > 0 -> index(acc, {p, n}, {:definition, name, hit["arity"]})
          _ -> acc
        end
      _, acc -> acc
    end)
  end

  def ingest(e, "editor_find_references", %{"references" => refs}) when is_list(refs) do
    Enum.reduce(refs, e, fn
      %{"at" => at, "source" => source}, acc when is_binary(at) and is_binary(source) ->
        case Regex.run(~r/^(.+):([0-9]{1,8})$/, at) do
          [_, path, number] -> index(acc, {path, String.to_integer(number)}, {:reference, String.trim(source)})
          _ -> acc
        end
      _, acc -> acc
    end)
  end

  def ingest(e, _, _), do: e

  defp index(e, key, value) when map_size(e.index) < @limit,
    do: %{e | index: Map.put(e.index, key, value)}
  defp index(e, _, _), do: e

  # Preserve newlines so only a contiguous, byte-complete file is parsed.
  defp read(e, p, first, text, page) do
    rows = Regex.scan(~r/[^\n]*\n|[^\n]+$/u, text) |> List.flatten()
    rows = if page["truncated"] == true and not String.ends_with?(text, "\n"),
      do: Enum.drop(rows, -1), else: rows
    incoming = Map.new(Enum.with_index(rows, first), fn {v, n} -> {n, v} end)
    size = page["byte_size"]
    file = Map.get(e.files, p, %{size: size, rows: %{}, parsed: false})

    resized = is_integer(size) and is_integer(file.size) and file.size != size
    size = size || file.size
    changed = resized or Enum.any?(incoming, fn {n, v} ->
      Map.has_key?(file.rows, n) and file.rows[n] != v
    end)

    {e, file} =
      if changed do
        stale = for {{^p, n, _}, _} <- e.facts, do: "#{p}:#{n}"
        next = %{e | revision: e.revision + 1, facts: Map.reject(e.facts, fn {{path, _, _}, _} -> path == p end),
                     stale: Enum.take(Enum.uniq(stale ++ e.stale), 20),
                     files: Map.delete(e.files, p)}
        {next, %{size: size, rows: %{}, parsed: false}}
      else
        {e, file}
      end

    e = %{e | observed: e.observed + 1}
    cond do
      first + length(rows) > 100_001 -> e
      file.parsed or (map_size(e.files) >= @max_files and not Map.has_key?(e.files, p)) -> e
      true ->
        merged = Map.merge(file.rows, incoming)
        bytes = Enum.reduce(merged, 0, fn {_, line}, acc -> acc + byte_size(line) end)
        complete = bytes > 0 and bytes == size and bytes <= @file_limit and
          Enum.max(Map.keys(merged)) == map_size(merged)

        e = Enum.reduce(incoming, e, fn {n, line}, acc ->
          case Regex.run(~r/^\s*defp?\s+([a-z_][\w!?]*)/u, line) do
            [_, name] -> add(acc, p, n, :definition, name, :identified)
            _ -> acc
          end
        end)

        {e, parsed} =
          if complete do
            source = for n <- 1..map_size(merged), into: "", do: merged[n]
            parse(e, p, source)
          else
            {e, false}
          end

        kept = if bytes <= @file_limit, do: merged, else: %{}
        %{e | files: Map.put(e.files, p, %{size: size, rows: kept, parsed: parsed})}
    end
  end

  # Never evaluate or expand workspace code. Keep user-defined identifiers
  # as strings when not already present in the VM atom table.
  defp parse(e, p, text) do
    opts = [existing_atoms_only: true, static_atoms_encoder: &identifier/2]
    case Code.string_to_quoted(text, opts) do
      {:ok, ast} ->
        clean = Map.reject(e.facts, fn {{path, _, _}, _} -> path == p end)
        {walk(ast, p, %{e | facts: clean}), true}
      _ -> {e, false}
    end
  rescue
    _ -> {e, false}
  end

  defp identifier(name, _) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> {:ok, name}
  end

  defp walk({q, _, _}, _, e) when q in [:quote, "quote"], do: e
  defp walk({kind, meta, [head | rest]}, p, e) when kind in [:def, :defp, "def", "defp"] do
    head = case head do
      {:when, _, [h | _]} -> h
      h -> h
    end

    e = case head do
      {name, _, args} when is_binary(name) or is_atom(name) ->
        arity = if is_list(args), do: length(args), else: 0
        add(e, p, meta[:line], :definition, "#{name}/#{arity}", :verified)
      _ -> e
    end
    walk(rest, p, e)
  end

  defp walk({{:., _, [{:__aliases__, _, parts}, fun]}, meta, args}, p, e)
       when is_list(parts) and is_list(args) and (is_atom(fun) or is_binary(fun)) do
    e = if Enum.all?(parts, &(is_binary(&1) or is_atom(&1))) do
      label = "#{Enum.join(parts, ".")}.#{fun}"
      add(e, p, meta[:line], :call_site, label, :verified)
    else
      e
    end
    walk(args, p, e)
  end

  defp walk({kind, meta, [title | rest]}, p, e) when kind in [:test, "test"] and is_binary(title) do
    walk(rest, p, add(e, p, meta[:line], :test_declaration, String.slice(title, 0, 96), :verified))
  end

  defp walk({_, _, args}, p, e) when is_list(args), do: walk(args, p, e)
  defp walk({_, value}, p, e), do: walk(value, p, e)
  defp walk(items, p, e) when is_list(items), do: Enum.reduce(items, e, &walk(&1, p, &2))
  defp walk(_, _, e), do: e

  defp add(e, p, n, kind, label, status) when is_integer(n) and map_size(e.facts) < @limit do
    key = {p, n, label}
    fact = %{path: p, line: n, kind: kind, label: label, status: status}
    %{e | facts: Map.put(e.facts, key, fact)}
  end
  defp add(e, _, _, _, _, _), do: e

  defp terms(text) do
    text
    |> String.replace(~r/([a-z])([A-Z])/, "\\1 \\2")
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.reject(&(byte_size(&1) < 3 or &1 in ~w(the and for this that file from with review inspect)))
    |> Enum.flat_map(fn
      "persistence" -> ~w(persist transaction save insert update repo)
      "registration" -> ~w(register registration entry)
      "activation" -> ~w(activate active entry)
      "dialogue" -> ~w(dialogue talk topic)
      "tests" -> ~w(test)
      "handlers" -> ~w(handler handle apply transition)
      token -> [String.replace(token, ~r/(?<!s)s$/, "")]
    end)
    |> MapSet.new()
  end

  @spec report(map() | nil) :: binary()
  def report(nil), do: ""
  def report(e) do
    r = summary(e)
    examples =
      (Enum.flat_map(r.objectives, & &1.leads) ++ r.examples)
      |> Enum.uniq()
      |> Enum.take(8)
      |> Enum.map_join("\n", fn f ->
        label = String.replace(f.label, ~r/[\r\n`]/, " ")
        "- #{f.status} #{f.kind} `#{label}` at `#{f.path}:#{f.line}`"
      end)

    """

    ### Local evidence checks

    Parsed syntax: #{r.verified} facts. Source-only leads: #{r.identified}. Index agreements: #{r.corroborated}.
    Index/source conflicts: #{inspect(r.contradicted)}. Superseded locations: #{inspect(r.stale)}.
    Objectives without matching syntax leads: #{inspect(r.unresolved, charlists: :as_lists)}.
    These checks cover source structure. They do not establish runtime behavior or test outcomes.

    #{examples}
    """
  end

  @spec summary(map()) :: map()
  def summary(e) do
    facts = Enum.map(Map.values(e.facts), fn f ->
      case e.index[{f.path, f.line}] do
        {:definition, name, arity} when f.kind == :definition and f.status == :verified ->
          matches = if is_integer(arity), do: f.label == "#{name}/#{arity}",
            else: String.starts_with?(f.label, name <> "/")
          if matches, do: Map.put(f, :index_agrees, true), else: f
        _ -> f
      end
    end)

    conflicts = for {{p, n}, {:reference, src}} <- e.index,
      row = get_in(e.files, [p, :rows, n]), is_binary(row), String.trim(row) != src,
      do: "#{p}:#{n}"

    searchable = Enum.map(facts, fn f ->
      label = if f.kind == :test_declaration, do: "test " <> f.label, else: f.label
      {terms(label), f}
    end)

    objectives = for {id, cues} <- e.objectives do
      matches =
        searchable
        |> Enum.map(fn {tokens, f} -> {MapSet.size(MapSet.intersection(cues, tokens)), f} end)
        |> Enum.filter(fn {score, _} -> score > 0 end)
        |> Enum.sort_by(fn {score, f} -> {-score, f.status != :verified, f.path, f.line} end)
        |> Enum.take(2)
        |> Enum.map(&elem(&1, 1))
      %{id: id, leads: matches}
    end

    examples =
      facts
      |> Enum.sort_by(fn f -> {f.status != :verified, f.path, f.line, f.label} end)
      |> Enum.take(5)

    %{examples: examples, observed_pages: e.observed, verified: Enum.count(facts, &(&1.status == :verified)),
      identified: Enum.count(facts, &(&1.status == :identified)),
      corroborated: Enum.count(facts, &Map.get(&1, :index_agrees, false)),
      contradicted: Enum.take(conflicts, 8), stale: Enum.take(e.stale, 8),
      unresolved: for(%{id: id, leads: []} <- objectives, do: id),
      objectives: objectives}
  end
end
