defmodule Llm.ProjectMemory.Builder do
  @moduledoc """
  Builds project-memory snapshots from files on disk.

  This is intentionally deterministic and local. It reads files, extracts cheap
  structural metadata, chunks content, and returns an in-memory
  `Llm.ProjectMemory` snapshot that later prompt builders can select from.
  """

  alias Llm.ProjectMemory
  alias Llm.ProjectMemory.FileChunk
  alias Llm.ProjectMemory.FileSummary
  alias Llm.Prompts

  @default_chunk_lines 120
  @default_chunk_overlap 20

  @type build_opts :: [
          project_id: String.t(),
          max_files: pos_integer() | nil,
          max_file_bytes: pos_integer(),
          chunk_lines: pos_integer(),
          chunk_overlap: non_neg_integer()
        ]

  @type file_memory_result :: %{
          summary: FileSummary.t(),
          chunks: [FileChunk.t()]
        }

  @spec build(String.t(), build_opts()) :: {:ok, ProjectMemory.snapshot()} | {:error, String.t()}
  def build(root_path, opts \\ []) when is_binary(root_path) and is_list(opts) do
    expanded_root = Path.expand(root_path)

    if File.dir?(expanded_root) do
      snapshot =
        expanded_root
        |> file_paths(opts)
        |> build_files(expanded_root, opts)
        |> Enum.reduce(ProjectMemory.new_snapshot(project_id: project_id(expanded_root, opts)), fn
          {:ok, %{summary: summary, chunks: chunks}}, acc ->
            acc
            |> ProjectMemory.put_file_summary(summary)
            |> ProjectMemory.put_file_chunks(chunks)

          {:error, _reason}, acc ->
            acc
        end)

      {:ok, snapshot}
    else
      {:error, "Root path is not a directory: #{expanded_root}"}
    end
  end

  @spec build_file(String.t(), String.t(), build_opts()) ::
          {:ok, file_memory_result()} | {:error, String.t()}
  def build_file(root_path, file_path, opts \\ [])
      when is_binary(root_path) and is_binary(file_path) and is_list(opts) do
    expanded_root = Path.expand(root_path)
    expanded_path = Path.expand(file_path)

    with :ok <- ensure_within_root(expanded_path, expanded_root),
         true <- Prompts.wanted_file?(expanded_path),
         {:ok, content} <- File.read(expanded_path) do
      relative_path = Path.relative_to(expanded_path, expanded_root)
      language = FileSummary.infer_language(relative_path)
      source_analysis = source_analysis(content, language)
      analysis = analyze_content(source_analysis)
      file_hash = sha256(content)

      summary =
        FileSummary.new(
          path: relative_path,
          language: language,
          sha256: file_hash,
          summary: summarize_file(relative_path, analysis),
          symbols: analysis.public_functions,
          module_names: analysis.defined_modules,
          last_seen_at: DateTime.utc_now(),
          metadata: %{
            byte_size: byte_size(content),
            line_count: line_count(content)
          }
        )

      chunks =
        content
        |> chunk_content(relative_path, source_analysis, opts)
        |> Enum.map(fn chunk ->
          %{
            chunk
            | file_id: file_hash,
              module_names: modules_for_chunk(chunk.content, analysis.defined_modules),
              symbols: symbols_for_chunk(chunk.content, analysis.public_functions)
          }
        end)

      {:ok, %{summary: summary, chunks: chunks}}
    else
      false -> {:error, "Unsupported file type: #{expanded_path}"}
      {:error, reason} -> {:error, format_file_error(expanded_path, reason)}
    end
  end

  # No file-count cap unless :max_files is given; size, vendored, minified,
  # lock and secret files are skipped by the shared policy.
  defp file_paths(root_path, opts) do
    root_path
    |> Llm.ProjectFiles.list(Keyword.take(opts, [:max_files, :max_file_bytes]))
    |> Map.fetch!(:files)
    |> Enum.map(& &1.path)
  end

  defp build_files(paths, root_path, opts) do
    paths
    |> Task.async_stream(&build_file(root_path, &1, opts), timeout: :infinity)
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, reason} -> {:error, inspect(reason)}
    end)
  end

  # Structural chunks (one per function, a header per module, windows for
  # the rest) for Elixir that parsed; line windows for everything else.
  defp chunk_content(content, path, source_analysis, opts) do
    chunk_opts = [
      window_lines: Keyword.get(opts, :chunk_lines, @default_chunk_lines),
      overlap: Keyword.get(opts, :chunk_overlap, @default_chunk_overlap)
    ]

    content
    |> Llm.SourceChunks.chunks(source_analysis, chunk_opts)
    |> Enum.with_index()
    |> Enum.map(fn {chunk, chunk_index} ->
      lines = String.split(chunk.content, "\n")

      FileChunk.from_lines(path, lines, chunk_index,
        id: "#{path}:#{chunk_index}",
        start_line: chunk.start_line,
        end_line: chunk.end_line,
        summary: summarize_chunk(path, chunk.start_line, chunk.end_line, lines),
        metadata: %{chunk_strategy: chunk.strategy, module: chunk.module, symbol: chunk.symbol}
      )
    end)
  end

  # Shared with ContextBuilder: resolves __MODULE__, nested and grouped
  # aliases, and never raises on source it cannot parse or resolve.
  defp source_analysis(content, "elixir"), do: Llm.SourceAnalysis.analyze(content)
  defp source_analysis(_content, _language), do: nil

  defp analyze_content(%{} = analysis) do
    %{
      defined_modules: analysis.defined_modules,
      referenced_modules: analysis.referenced_modules,
      public_functions: analysis.public_functions
    }
  end

  defp analyze_content(nil) do
    %{defined_modules: [], referenced_modules: [], public_functions: []}
  end

  defp summarize_file(path, analysis) do
    modules = Enum.take(analysis.defined_modules, 3)
    functions = Enum.take(analysis.public_functions, 6)

    cond do
      modules != [] and functions != [] ->
        "Defines #{Enum.join(modules, ", ")} with public functions #{Enum.join(functions, ", ")}."

      modules != [] ->
        "Defines #{Enum.join(modules, ", ")}."

      functions != [] ->
        "Contains public functions #{Enum.join(functions, ", ")}."

      true ->
        "#{path} project file."
    end
  end

  defp summarize_chunk(path, start_line, end_line, lines) do
    heading =
      lines
      |> Enum.find(fn line ->
        trimmed = String.trim(line)
        String.starts_with?(trimmed, ["defmodule ", "def ", "defp ", "defmacro "])
      end)

    case heading do
      nil -> "#{path}:#{start_line}-#{end_line}"
      line -> "#{path}:#{start_line}-#{end_line} around #{String.trim(line)}"
    end
  end

  defp modules_for_chunk(content, module_names) do
    Enum.filter(module_names, &String.contains?(content, &1))
  end

  defp symbols_for_chunk(content, symbols) do
    Enum.filter(symbols, fn symbol ->
      String.contains?(content, "def #{symbol}") or String.contains?(content, "#{symbol}(")
    end)
  end

  defp ensure_within_root(path, root_path) do
    relative = Path.relative_to(path, root_path)

    if String.starts_with?(relative, "..") do
      {:error, "File is outside project root: #{path}"}
    else
      :ok
    end
  end

  defp project_id(root_path, opts) do
    Keyword.get(opts, :project_id, Path.basename(root_path))
  end

  defp line_count(content) do
    content
    |> String.split("\n")
    |> length()
  end

  defp sha256(content) when is_binary(content) do
    :crypto.hash(:sha256, content)
    |> Base.encode16(case: :lower)
  end

  defp format_file_error(path, reason) when is_atom(reason),
    do: "#{path}: #{:file.format_error(reason)}"

  defp format_file_error(path, reason), do: "#{path}: #{inspect(reason)}"
end
