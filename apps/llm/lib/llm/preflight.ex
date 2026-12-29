defmodule Llm.Preflight do
  @moduledoc """
  Bounded read-only discovery before inference. All reads use the assignment's
  tool allowlist and workspace router. Only selected excerpts enter the prompt.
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

  @spec run(map(), String.t(), [String.t()], function()) :: map()
  def run(s, question, allowed, router) do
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

    # Round-robin keeps the first large file from consuming all evidence slots.
    lines =
      for i <- 0..5, group <- Enum.reverse(groups), row = Enum.at(group, i), row != nil, do: row

    lines = Enum.take(lines, 32)

    stats = %{
      queries: length(indexed),
      misses: Enum.count(indexed, &match?({:ok, %{symbols: []}}, &1)),
      errors: Enum.count(indexed, &match?({:error, _}, &1)),
      hits: length(symbols),
      refs: length(refs),
      files: length(groups),
      agreements: Evidence.summary(e).corroborated,
      mismatches: Enum.count(hits, &mismatch?(&1, e))
    }

    hashes =
      Enum.reduce(lines, s.lines, fn [p, n, line], acc ->
        Map.put(acc, {p, n}, :crypto.hash(:sha256, line))
      end)

    Logger.info("Symbrella V7 local discovery #{inspect(stats)}")
    Llm.VeniceRun.progress(%{preflight: stats})
    Map.merge(s, %{evidence: e, lines: hashes, preflight: lines, discovery: stats})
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
    |> Enum.take(6)
    |> Enum.map(fn {_, n, line} -> [path, n, line] end)
  end
end
