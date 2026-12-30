defmodule Llm.Preflight do
  @moduledoc """
  Objective-oriented read-only discovery before inference. Reads use the
  assignment's tool allowlist and workspace router; complete retrieved chunks
  are allocated against the selected model's context budget.
  """
  require Logger
  alias SymbrellaCore.Evidence

  @overview ~r/architectur|entry points?|main modules?|supervision|umbrella|incomplete implementations?|workspace overview/i
  @marker ~r/\b(TODO|FIXME|not implemented|not yet|unsupported|pending|stub|not ported|unimplemented)\b/i
  @structure ~r/^\s*(defmodule |use (?:Application|Supervisor|Phoenix)|def (?:project|application|start|init|child_spec)\b|(?:apps_path|app|mod|extra_applications):|children\s*=|Supervisor\.start_link|scope |pipe_through |plug .*Router|(?:get|post) ")/
  @special ~w(mix.exs application.ex endpoint.ex router.ex supervisor.ex Program.cs
              main.py __main__.py main.rs lib.rs main.go main.cpp main.c main.ts index.js
              CMakeLists.txt Cargo.toml pyproject.toml package.json go.mod pom.xml build.gradle)
  @manifest ~w(.csproj .fsproj .sln .uproject .uplugin)
  @declaration ~r/^(?:(?:public|internal|private|static|protected|async|pub|export|abstract|sealed|partial|default|virtual|override|final) +)*(?:class|namespace|interface|struct|record|enum|def|fn|func|function|trait|impl|type|fun|object|module)\b/
  @build ~r/^(?:<Project[ >]|<PackageReference |<TargetFramework>|\[package\]|\[project\]|"(?:name|main|scripts)" *:|project\()/

  @spec run(map(), String.t(), [String.t()], function(), keyword()) :: map()
  def run(s, question, allowed, router, opts \\ []) do
    root = s.memory.root

    ask = fn name, args ->
      if name in allowed do
        safe_call(router, name, Map.put(args, "root", root))
      else
        :disabled
      end
    end

    overview = Regex.match?(@overview, question)
    named = named_sources(question)
    foreign = named != [] and not Enum.any?(named, &String.ends_with?(&1, [".ex", ".exs"]))
    queries = if foreign, do: [], else: queries(question, overview)

    indexed =
      for query <- queries, "editor_find_symbol" in allowed, do: ask.("editor_find_symbol", query)

    symbols =
      Enum.flat_map(indexed, fn
        {:ok, %{symbols: rows}} -> Enum.take(rows, 32)
        _ -> []
      end)

    refs =
      case Enum.find(symbols, &(source?(&1.path) and is_binary(&1[:module]))) do
        nil ->
          []

        hit ->
          case ask.("editor_find_references", %{"module" => hit.module, "include_source" => false}) do
            {:ok, %{references: rows}} -> Enum.take(rows, 6)
            _ -> []
          end
      end

    files =
      if overview or Enum.any?(named, &(Path.basename(&1) == &1)) do
        case ask.("editor_list_files", %{"max_entries" => 2500}) do
          {:ok, %{files: entries}} ->
            entries |> Enum.map(& &1.path) |> Enum.filter(&source?/1)

          _ ->
            []
        end
      else
        []
      end

    markers =
      if Regex.match?(~r/incomplete|stub|todo|unfinished|unimplemented/i, question) do
        Enum.flat_map(["not implemented", "TODO", "not yet"], fn word ->
          case ask.("editor_search_workspace", %{
                 "query" => word,
                 "extensions" => Llm.SourceTypes.search_extensions(),
                 "max_results" => 12
               }) do
            {:ok, %{matches: matches}} -> Enum.filter(matches, &source?(&1.path)) |> Enum.take(2)
            _ -> []
          end
        end)
      else
        []
      end

    structural =
      Enum.flat_map(@special, fn name ->
        files
        |> Enum.filter(&(Path.basename(&1) == name))
        |> Enum.sort_by(&{byte_size(&1), &1})
        |> Enum.take(if(name == "mix.exs", do: 3, else: 1))
      end)

    explicit =
      Enum.map(named, fn path ->
        if path == Path.basename(path) do
          case Enum.filter(files, &(Path.basename(&1) == path)) do
            [unique] -> unique
            _ -> path
          end
        else
          path
        end
      end)

    projects = files |> Enum.filter(&String.ends_with?(&1, @manifest)) |> Enum.take(2)

    samples =
      if overview,
        do:
          files
          |> Enum.filter(&Llm.SourceTypes.code?/1)
          |> Enum.uniq_by(&Llm.SourceTypes.language/1),
        else: []

    focused = if overview, do: [], else: Enum.take(Enum.map(symbols, & &1.path), 4)

    paths =
      (explicit ++
         focused ++
         projects ++
         structural ++
         Enum.take(Enum.map(markers, & &1.path), 3) ++
         Enum.take(Enum.filter(files, &String.ends_with?(&1, "_controller.ex")), 1) ++
         Enum.map(refs, &ref_path/1) ++ Enum.map(symbols, & &1.path) ++ samples)
      |> Enum.filter(&source?/1)
      |> Enum.uniq()
      |> Enum.take(12)

    hits = Enum.filter(symbols, &(&1.path in paths))
    e = Evidence.ingest(s.evidence, "editor_find_symbol", %{"symbols" => json(hits)})

    {e, groups} =
      Enum.reduce(paths, {e, []}, fn path, {acc, groups} ->
        marker = Enum.find(markers, &(&1.path == path))
        first = if marker && path not in structural, do: max(1, marker.line - 12), else: 1

        case ask.("editor_read_file", %{
               "path" => path,
               "start_line" => first,
               "max_bytes" => 48_000
             }) do
          {:ok, %{path: ^path, content: text, start_line: ^first} = page} when is_binary(text) ->
            if String.valid?(text) do
              acc = Evidence.ingest(acc, "editor_read_file", json(page))
              {acc, [select_lines(page, hits, refs) | groups]}
            else
              {acc, groups}
            end

          _ ->
            {acc, groups}
        end
      end)

    lines = Enum.reverse(groups) |> Enum.concat()

    {e, retrieved, retrieval_stats} = hybrid_retrieval(s, ask, allowed, e)
    budget = evidence_budget(opts)
    {lines, assembly_stats} = Llm.ContextAssembly.assemble(retrieved, lines, budget)

    lines = Enum.uniq_by(lines, fn [path, line, _text] -> {path, line} end)
    selected_paths = MapSet.new(lines, fn [path, _, _] -> path end)
    selected_chunks = Enum.filter(retrieved, &MapSet.member?(selected_paths, &1.path))

    outline_candidates =
      (paths ++ Enum.map(selected_chunks, & &1.path)) |> Enum.uniq() |> Enum.map(&%{path: &1})

    outlines = ingest_outlines(outline_candidates, ask, allowed, e)
    e = outlines.evidence

    stats = %{
      queries: length(indexed),
      misses: Enum.count(indexed, &match?({:ok, %{symbols: []}}, &1)),
      errors: Enum.count(indexed, &match?({:error, _}, &1)),
      hits: length(symbols),
      refs: length(refs),
      files: length(groups),
      candidates_discovered: retrieval_stats.candidates,
      chunks_selected: assembly_stats.selected_chunks,
      semantic_chunks_selected:
        Enum.count(selected_chunks, &is_integer(get_in(&1, [:retrieval, :semantic_rank]))),
      evidence_tokens: assembly_stats.evidence_tokens,
      context_budget: budget,
      embedding_cache_hits: retrieval_stats.cache_hits,
      embedding_cache_misses: max(retrieval_stats.candidates - retrieval_stats.cache_hits, 0),
      semantic_queries: retrieval_stats.queries,
      vector_candidates: retrieval_stats.semantic_candidates,
      structural_candidates: length(outline_candidates),
      retrieval_duration_ms: retrieval_stats.duration_ms,
      embedding_provider: retrieval_stats.embedding_provider,
      embedding_model: retrieval_stats.embedding_model,
      embedding_server_available: retrieval_stats.embedding_server_available,
      fallback_reasons: retrieval_stats.fallback_reasons,
      repeated_reads: retrieval_stats.repeated_reads,
      objective_coverage: length(assembly_stats.objective_ids),
      semantic_candidates: retrieval_stats.semantic_candidates,
      keyword_candidates: retrieval_stats.keyword_candidates,
      structural_facts: outlines.facts,
      duplicate_chunks_removed: assembly_stats.duplicate_chunks_removed,
      agreements: Evidence.summary(e).corroborated,
      mismatches: Enum.count(hits, &mismatch?(&1, e))
    }

    hashes =
      Enum.reduce(lines, s.lines, fn [p, n, line], acc ->
        Map.put(acc, {p, n}, :crypto.hash(:sha256, line))
      end)

    Logger.info("Symbrella V9 retrieval #{inspect(stats)}")
    Llm.VeniceRun.progress(%{preflight: stats})

    Map.merge(s, %{
      evidence: e,
      lines: hashes,
      preflight: lines,
      discovery: stats,
      objective_evidence: objective_evidence(lines, s.plan)
    })
  end

  defp safe_call(router, name, args) do
    router.(name, args)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp queries(question, overview) do
    named =
      for [_, name, arity] <- Regex.scan(~r/\b([a-z_][a-z0-9_!?]*)\/(\d{1,2})\b/, question),
          do: %{"name" => name, "arity" => String.to_integer(arity)}

    modules =
      for [mod] <- Regex.scan(~r/\b[A-Z]\w*(?:\.[A-Z]\w*)+\b/, question),
          do: %{"module" => mod}

    base = if overview, do: ~w(start application project init child_spec), else: []
    (named ++ modules ++ Enum.map(base, &%{"name" => &1})) |> Enum.uniq() |> Enum.take(6)
  end

  defp named_sources(question) do
    ~r{(?<![\w./-])(?:[\w-]+/)*[\w.-]+\.[A-Za-z0-9]+(?![\w/])}
    |> Regex.scan(question)
    |> List.flatten()
    |> Enum.filter(&source?/1)
    |> Enum.uniq()
    |> Enum.take(6)
  end

  defp source?(path) when is_binary(path) do
    byte_size(path) <= 300 and Path.type(path) == :relative and
      Enum.all?(
        Path.split(path),
        &(&1 not in [
            "deps",
            "_build",
            "vendor",
            "node_modules",
            "test",
            "test_support",
            "bin",
            "obj",
            "target",
            "dist",
            "venv",
            "__pycache__"
          ] and
            not String.starts_with?(&1, "."))
      ) and
      (Llm.SourceTypes.code?(path) or Path.basename(path) in @special or
         String.ends_with?(path, @manifest))
  end

  defp source?(_), do: false

  defp ref_path(%{at: at}), do: String.replace(at, ~r/:\d+$/, "")
  defp ref_path(_), do: nil
  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  defp mismatch?(hit, e) do
    n = hit[:def_line]
    file = e.files[hit.path]

    is_integer(n) and is_map(file) and file.parsed and map_size(e.facts) < 1200 and
      not Map.has_key?(e.facts, {hit.path, n, "#{hit.name}/#{hit.arity}"})
  end

  defp select_lines(page, symbols, refs) do
    path = page.path
    points = for h <- symbols, h.path == path, do: h[:def_line] || h.start_line
    rows = String.split(page.content, "\n")
    rows = if page[:truncated] == true, do: Enum.drop(rows, -1), else: rows

    rows
    |> Enum.with_index(page.start_line)
    |> Enum.flat_map(fn {raw, n} ->
      line = String.trim(raw)

      rank =
        cond do
          byte_size(line) not in 5..200 ->
            nil

          Regex.match?(~r/password|api_key|secret|token\s*[:=]|bearer /i, line) ->
            nil

          Regex.match?(@marker, line) ->
            0

          Regex.match?(
            ~r/^(?:defmodule |apps_path:|mod:|Supervisor\.start_link|plug .*Router|scope )/,
            line
          ) ->
            1

          n in points or Enum.any?(refs, &(&1.at == "#{path}:#{n}")) ->
            1

          Regex.match?(@structure, line) ->
            2

          Regex.match?(@declaration, line) or Regex.match?(@build, line) ->
            2

          Regex.match?(~r/^(?:public|internal|private|protected|static) .+\(/, line) ->
            3

          Regex.match?(
            ~r/^(?:import |from .* import |use |#include |using |package |void main\()/,
            line
          ) ->
            4

          Regex.match?(~r/\.(?:Repo|Endpoint|Supervisor)\b|\{:(?:phoenix|ecto_sql|bandit),/, line) ->
            3

          true ->
            nil
        end

      if rank, do: [{rank, n, line}], else: []
    end)
    |> Enum.sort()
    |> Enum.map(fn {_, n, line} -> [path, n, line] end)
  end

  defp hybrid_retrieval(s, ask, allowed, evidence) do
    started = System.monotonic_time(:millisecond)

    if "editor_hybrid_search" in allowed do
      {candidates, evidence, read_keys} =
        s.plan
        |> Enum.with_index(1)
        |> Enum.reduce({[], evidence, MapSet.new()}, fn {objective, objective_id},
                                                        {acc, ev, read_keys} ->
          case ask.("editor_hybrid_search", %{"query" => objective, "limit" => 40}) do
            {:ok, %{chunks: chunks} = result} when is_list(chunks) ->
              ev = Evidence.ingest(ev, "editor_hybrid_search", json(result))
              objective_chunks(chunks, objective, objective_id, ask, ev, read_keys, acc)

            _ ->
              {acc, ev, read_keys}
          end
        end)

      semantic = Enum.count(candidates, &is_integer(get_in(&1, [:retrieval, :semantic_rank])))

      embedding = Application.get_env(:llm, :embeddings, [])
      health = Llm.Embeddings.health()

      health_reason =
        case health do
          {:ok, _} -> nil
          {:error, reason} -> inspect(reason)
        end

      fallback_reasons =
        cond do
          health_reason -> [health_reason]
          semantic == 0 -> ["no_semantic_ranked_chunks_returned_by_workspace_index"]
          true -> []
        end

      {evidence, candidates,
       %{
         queries: length(s.plan),
         candidates: length(candidates),
         semantic_candidates: semantic,
         keyword_candidates: length(candidates) - semantic,
         cache_hits: Enum.count(candidates, &(field(&1, :embedding_cache_hit) == true)),
         repeated_reads: max(length(candidates) - MapSet.size(read_keys), 0),
         duration_ms: System.monotonic_time(:millisecond) - started,
         embedding_provider: Keyword.get(embedding, :provider),
         embedding_model: Keyword.get(embedding, :model),
         embedding_server_available: match?({:ok, _}, health),
         fallback_reasons: fallback_reasons
       }}
    else
      {evidence, [],
       %{
         candidates: 0,
         queries: 0,
         semantic_candidates: 0,
         keyword_candidates: 0,
         cache_hits: 0,
         repeated_reads: 0,
         duration_ms: System.monotonic_time(:millisecond) - started,
         embedding_provider: nil,
         embedding_model: nil,
         embedding_server_available: false,
         fallback_reasons: ["hybrid_search_tool_unavailable"]
       }}
    end
  end

  defp objective_chunks(chunks, objective, objective_id, ask, evidence, read_keys, acc) do
    Enum.reduce(chunks, {acc, evidence, read_keys}, fn chunk, {kept, ev, read_keys} ->
      path = field(chunk, :path)
      first = field(chunk, :start_line)
      last = field(chunk, :end_line)
      key = {path, first, last}

      with true <- source?(path),
           true <- is_integer(first) and first > 0 and is_integer(last) and last >= first,
           {:ok, %{path: ^path, start_line: ^first, content: content} = page} <-
             ask.("editor_read_file", %{
               "path" => path,
               "start_line" => first,
               "end_line" => last,
               "max_bytes" => 200_000
             }),
           true <- is_binary(content) and String.valid?(content) do
        rows = source_rows(path, first, content, page[:truncated] == true)
        ev = Evidence.ingest(ev, "editor_read_file", json(page))
        lexical_ids = if objective_match?(objective, content), do: [objective_id], else: []
        score = get_in(chunk, [:retrieval, :score]) || 0.0

        candidate = %{
          rows: rows,
          score: score,
          objectives: lexical_ids,
          source: key,
          path: path,
          start_line: first,
          end_line: last,
          embedding_model: field(chunk, :embedding_model)
        }

        {[candidate | kept], ev, MapSet.put(read_keys, key)}
      else
        _ -> {kept, ev, read_keys}
      end
    end)
  end

  defp source_rows(path, first, content, truncated?) do
    rows = String.split(content, "\n")
    rows = if truncated?, do: Enum.drop(rows, -1), else: rows

    rows
    |> Enum.with_index(first)
    |> Enum.map(fn {line, n} -> [path, n, String.trim_trailing(line, "\r")] end)
  end

  defp evidence_budget(opts) do
    max_tokens = opts[:max_tokens]
    schemas = opts[:tools] || []

    available =
      Llm.Budget.context_budget(max_tokens: max_tokens) - Llm.Budget.tools_tokens(schemas) -
        Llm.Budget.estimate_tokens(opts[:investigate] || "")

    max(div(available, 3), 0)
  end

  defp ingest_outlines(candidates, ask, allowed, evidence) do
    candidates
    |> Enum.map(& &1.path)
    |> Enum.uniq()
    |> Enum.reduce(%{evidence: evidence, facts: 0}, fn path, acc ->
      if "editor_source_outline" in allowed do
        case ask.("editor_source_outline", %{"path" => path}) do
          {:ok, outline} ->
            ev = Evidence.ingest(acc.evidence, "editor_source_outline", json(outline))
            %{acc | evidence: ev, facts: acc.facts + length(outline[:symbols] || [])}

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp objective_evidence(rows, objectives) do
    Enum.with_index(objectives, 1)
    |> Map.new(fn {objective, id} ->
      matches =
        rows
        |> Enum.filter(fn [_path, _line, text] -> objective_match?(objective, text) end)
        |> Enum.map(fn [path, line, _] -> %{path: path, line: line} end)

      {id, Enum.uniq(matches)}
    end)
  end

  defp objective_match?(objective, content) do
    terms =
      objective
      |> String.downcase()
      |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
      |> Enum.uniq()

    terms = Enum.reject(terms, &(String.length(&1) < 3))
    text = String.downcase(content)
    terms != [] and Enum.any?(terms, &String.contains?(text, &1))
  end

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_, _), do: nil
end
