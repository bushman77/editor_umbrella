defmodule Editor.ProjectIndex.FileIndex do
  @moduledoc """
  Builds the index rows for one file: reads it, hashes it, analyses Elixir
  with `Llm.SourceAnalysis` and cuts chunks with `Llm.SourceChunks`. No
  database access, so many files can be built concurrently and written by
  one process.

  The result always describes the file: a file that cannot be read gets
  status `failed`, Elixir that does not parse gets `parse_error` with line
  chunks, and every analysis diagnostic is kept.
  """

  require Logger

  alias Llm.ProjectMemory.FileSummary

  @type entry :: %{
          path: String.t(),
          relative: String.t(),
          size: non_neg_integer(),
          mtime: integer()
        }

  @type payload :: %{
          file: map(),
          modules: [map()],
          symbols: [map()],
          references: [map()],
          chunks: [map()]
        }

  # Never raises: it runs in a task linked to the indexer, so an exception
  # here would end the whole run. A failure is logged and recorded instead.
  @spec build(entry()) :: payload()
  def build(%{path: path, relative: relative} = entry) do
    case File.read(path) do
      {:ok, content} ->
        from_content(entry, content)

      {:error, reason} ->
        failed(entry, "read_error", "Could not read #{relative}: #{:file.format_error(reason)}")
    end
  rescue
    exception ->
      Logger.warning(
        "Indexing #{relative} failed:\n" <> Exception.format(:error, exception, __STACKTRACE__)
      )

      failed(entry, "analysis_failed", Exception.message(exception))
  end

  @doc "Rows for a file whose read or analysis failed outright."
  @spec failed(entry(), String.t(), String.t()) :: payload()
  def failed(%{relative: relative} = entry, kind, message) do
    %{
      file:
        file_row(entry, %{
          language: FileSummary.infer_language(relative),
          sha256: nil,
          line_count: nil,
          status: "failed",
          diagnostics: [%{"kind" => kind, "line" => nil, "message" => message}]
        }),
      modules: [],
      symbols: [],
      references: [],
      chunks: []
    }
  end

  @spec from_content(entry(), String.t()) :: payload()
  def from_content(entry, content) do
    if String.valid?(content), do: from_text(entry, content), else: binary(entry, content)
  end

  # Not UTF-8 text (an image or build artefact with a text extension):
  # recorded with its hash so it is accounted for, but not chunked.
  defp binary(%{relative: relative} = entry, content) do
    %{
      file:
        file_row(entry, %{
          language: FileSummary.infer_language(relative),
          sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
          line_count: nil,
          status: "binary",
          diagnostics: [
            %{"kind" => "binary", "line" => nil, "message" => "Not UTF-8 text; not analysed"}
          ]
        }),
      modules: [],
      symbols: [],
      references: [],
      chunks: []
    }
  end

  defp from_text(%{relative: relative} = entry, content) do
    language = FileSummary.infer_language(relative)
    analysis = if language == "elixir", do: Llm.SourceAnalysis.analyze(content)

    status =
      cond do
        analysis == nil -> "indexed"
        Enum.any?(analysis.diagnostics, &(&1.kind == :parse_error)) -> "parse_error"
        Enum.any?(analysis.diagnostics, &(&1.kind == :analysis_failed)) -> "failed"
        true -> "indexed"
      end

    %{
      file:
        file_row(entry, %{
          language: language,
          sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
          line_count: content |> String.split("\n") |> length(),
          status: status,
          diagnostics: diagnostics(analysis)
        }),
      modules: modules(analysis),
      symbols: symbols(analysis),
      references: references(analysis),
      chunks: chunks(content, analysis, language)
    }
  end

  defp file_row(entry, attrs) do
    Map.merge(
      %{
        path: entry.relative,
        size: entry.size,
        mtime: entry.mtime,
        analyzer_version: Llm.SourceAnalysis.analyzer_version(),
        analyzed_at: DateTime.utc_now()
      },
      attrs
    )
  end

  defp diagnostics(nil), do: []

  defp diagnostics(analysis) do
    Enum.map(analysis.diagnostics, fn diagnostic ->
      %{
        "kind" => to_string(diagnostic.kind),
        "line" => diagnostic.line,
        "message" => diagnostic.message
      }
    end)
  end

  defp modules(nil), do: []

  defp modules(analysis) do
    Enum.map(analysis.modules, fn module ->
      %{
        name: module.name,
        kind: module.kind,
        parent: module.parent,
        line: module.line,
        end_line: module.end_line,
        moduledoc: if(is_binary(module.moduledoc), do: module.moduledoc),
        moduledoc_hidden: module.moduledoc == false,
        behaviours: module.behaviours,
        uses: module.uses,
        struct_fields: module.struct_fields,
        types: Enum.map(module.types, &stringify_keys/1),
        completeness: module.completeness
      }
    end)
  end

  defp symbols(nil), do: []

  defp symbols(analysis) do
    Enum.map(analysis.symbols, fn symbol ->
      %{
        module: symbol.module,
        name: symbol.name,
        arity: symbol.arity,
        arities: symbol.arities,
        kind: symbol.kind,
        visibility: symbol.visibility,
        clauses: Enum.map(symbol.clauses, &stringify_keys/1),
        spec: symbol.spec,
        doc: if(is_binary(symbol.doc), do: symbol.doc),
        doc_hidden: symbol.doc == false,
        impl: if(is_nil(symbol.impl), do: nil, else: to_string(symbol.impl)),
        delegate_to: symbol.delegate_to,
        start_line: symbol.start_line,
        def_line: symbol.def_line,
        end_line: symbol.end_line
      }
    end)
  end

  defp references(nil), do: []
  defp references(analysis), do: analysis.references

  defp chunks(content, analysis, language) do
    content
    |> Llm.SourceChunks.chunks(analysis, language: language)
    |> Enum.map(fn chunk ->
      chunk
      |> Map.put(:language, language)
      |> Map.put(:token_estimate, Llm.Budget.estimate_tokens(chunk.content))
    end)
  end

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
