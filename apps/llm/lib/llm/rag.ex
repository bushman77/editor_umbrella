defmodule Llm.Rag do
  @moduledoc """
  Retrieval augmented generation context boundary for editor requests.

  This module coordinates the retrieval side of an editor-assisted LLM request:
  it builds project memory, makes sure request-specific files are represented in
  that memory, retrieves context refs, and returns a prompt-ready context pack.
  """

  alias Llm.ContextPack
  alias Llm.ContextPack.TermRetrieval
  alias Llm.ProjectMemory

  @type context :: %{
          mode: :file | :folder,
          root_path: String.t(),
          question: String.t(),
          primary_path: String.t() | nil,
          files: [map()],
          messages: [map()],
          pack: ContextPack.t(),
          project_memory: ProjectMemory.snapshot()
        }

  @spec build_context(String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, context()} | {:error, term()}
  def build_context(root_path, selected_file, question, opts \\ [])
      when is_binary(root_path) and is_binary(question) and is_list(opts) do
    related_files = Keyword.get(opts, :related_files, [])

    related_file_specs =
      normalize_related_file_specs(Keyword.get(opts, :related_file_specs, []))

    related_files = related_file_paths(related_files, related_file_specs)
    open_files = Keyword.get(opts, :open_files, [])
    token_budget = Keyword.get(opts, :token_budget)
    conversation_id = Keyword.get(opts, :conversation_id)
    recent_messages = Keyword.get(opts, :recent_messages, [])
    conversation_summary = Keyword.get(opts, :conversation_summary)

    with {:ok, project_memory} <- ProjectMemory.Cache.get(root_path),
         {:ok, project_memory} <-
           ensure_selected_file_memory(project_memory, root_path, selected_file),
         {:ok, project_memory} <-
           ensure_related_files_memory(project_memory, root_path, related_files),
         {:ok, project_memory} <-
           ensure_related_files_memory(project_memory, root_path, open_files),
         extra_refs =
           refs_for_related_files(project_memory, root_path, related_files, related_file_specs),
         open_refs = refs_for_open_files(project_memory, root_path, open_files),
         pack <-
           ContextPack.Builder.build(project_memory, %{
             question: question,
             current_file: relative_selected_file(root_path, selected_file),
             related_file_specs: relativize_related_file_specs(root_path, related_file_specs),
             extra_refs: extra_refs,
             open_refs: open_refs,
             token_budget: token_budget,
             conversation_id: conversation_id,
             recent_messages: recent_messages,
             conversation_summary: conversation_summary
           }) do
      {:ok,
       %{
         mode: context_mode(selected_file),
         root_path: Path.expand(root_path),
         question: question,
         primary_path: selected_file,
         files: context_files(pack),
         messages: pack.messages,
         pack: pack,
         project_memory: project_memory
       }}
    end
  end

  @doc """
  Retrieved project snippets for the native tool loop, rendered as one
  prompt-ready string (`""` when nothing relevant was found).

  Uses the same cached project memory and retrieval as `build_context/4`, but
  returns only function-sized chunk bodies, skipping files the caller already
  sends in full (the selected file and `:exclude_paths`, typically open editor
  buffers). Oversized chunks can contribute a shorter
  excerpt around a matching line. Output stays within `:max_chars`.

  Options: `:max_chars` (default 12_000), `:exclude_paths`, plus any
  `build_context/4` option.
  """
  @spec snippet_context(String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def snippet_context(root_path, selected_file, question, opts \\ [])
      when is_binary(root_path) and is_binary(question) and is_list(opts) do
    max_chars = Keyword.get(opts, :max_chars, 12_000)

    excluded =
      opts
      |> Keyword.get(:exclude_paths, [])
      |> List.wrap()
      |> Kernel.++(List.wrap(selected_file))
      |> Enum.map(&relative_selected_file(root_path, &1))
      |> MapSet.new()

    # Budget is enforced here, in characters, after exclusions. A tiny token
    # budget would let the selected file's own chunks crowd out the rest.
    build_opts =
      opts
      |> Keyword.drop([:max_chars, :exclude_paths])
      |> Keyword.put(:token_budget, 1_000_000)

    with {:ok, context} <- build_context(root_path, selected_file, question, build_opts) do
      terms = TermRetrieval.terms(question)

      snippets =
        context.pack.refs
        |> Enum.filter(&(&1.type == :file_chunk and is_binary(&1.path)))
        |> Enum.reject(&MapSet.member?(excluded, &1.path))
        |> Enum.uniq_by(&{&1.path, &1.start_line, &1.end_line})
        |> Enum.map_reduce(max_chars, fn ref, remaining ->
          text = render_snippet(context.project_memory, ref, terms, remaining)
          {text, remaining - String.length(text)}
        end)
        |> elem(0)

      {:ok, Enum.join(snippets)}
    end
  end

  defp render_snippet(_memory, _ref, _terms, 0), do: ""

  defp render_snippet(project_memory, ref, terms, remaining) do
    project_memory
    |> ProjectMemory.get_file_chunks(ref.path)
    |> Enum.find(&(&1.start_line == ref.start_line and &1.end_line == ref.end_line))
    |> case do
      %{content: content} when is_binary(content) and content != "" ->
        full = snippet(ref.path, ref.start_line, ref.end_line, content)

        if String.length(full) <= remaining,
          do: full,
          else: excerpt(ref, content, terms, remaining)

      _missing ->
        ""
    end
  end

  # A fixed-size JavaScript chunk can exceed the entire snippet allowance.
  # Keep whole lines around the strongest match, with the actual source range.
  defp excerpt(ref, content, terms, remaining) do
    lines = String.split(content, "\n")

    {score, index} =
      lines
      |> Enum.with_index(fn line, i -> {TermRetrieval.match_count(line, terms), i} end)
      |> Enum.max_by(&elem(&1, 0))

    if score == 0 do
      ""
    else
      Enum.find_value([{2, 6}, {1, 1}, {0, 0}], "", fn {before, after_count} ->
        first = max(0, index - before)
        last = min(length(lines) - 1, index + after_count)
        body = lines |> Enum.slice(first..last) |> Enum.join("\n")
        text = snippet(ref.path, ref.start_line + first, ref.start_line + last, body)
        if String.length(text) <= remaining, do: text
      end)
    end
  end

  defp snippet(path, first, last, content) do
    """
    FILE: #{path} (lines #{first}-#{last})
    ```#{ProjectMemory.FileSummary.infer_language(path)}
    #{content}
    ```
    """
  end

  defp context_mode(nil), do: :folder
  defp context_mode(_selected_file), do: :file

  defp ensure_selected_file_memory(project_memory, _root_path, nil), do: {:ok, project_memory}

  defp ensure_selected_file_memory(project_memory, root_path, selected_file)
       when is_binary(selected_file) do
    relative_path = relative_selected_file(root_path, selected_file)

    if ProjectMemory.file_known?(project_memory, relative_path) do
      {:ok, project_memory}
    else
      case ProjectMemory.Builder.build_file(root_path, selected_file) do
        {:ok, %{summary: summary, chunks: chunks}} ->
          project_memory =
            project_memory
            |> ProjectMemory.put_file_summary(summary)
            |> ProjectMemory.put_file_chunks(chunks)

          {:ok, project_memory}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp ensure_related_files_memory(project_memory, root_path, related_files) do
    project_memory =
      related_files
      |> normalize_related_files()
      |> Enum.reduce(project_memory, fn related_file, project_memory ->
        relative_path = relative_selected_file(root_path, related_file)

        cond do
          ProjectMemory.file_known?(project_memory, relative_path) ->
            project_memory

          not File.regular?(related_file) ->
            project_memory

          true ->
            case ProjectMemory.Builder.build_file(root_path, related_file) do
              {:ok, %{summary: summary, chunks: chunks}} ->
                project_memory
                |> ProjectMemory.put_file_summary(summary)
                |> ProjectMemory.put_file_chunks(chunks)

              {:error, _reason} ->
                project_memory
            end
        end
      end)

    {:ok, project_memory}
  end

  defp refs_for_related_files(_project_memory, _root_path, _related_files, [_spec | _rest]) do
    []
  end

  defp refs_for_related_files(project_memory, root_path, related_files, []) do
    related_files
    |> normalize_related_files()
    |> Enum.flat_map(fn related_file ->
      project_memory
      |> ProjectMemory.refs_for_path(relative_selected_file(root_path, related_file))
    end)
  end

  defp refs_for_open_files(project_memory, root_path, open_files) do
    open_files
    |> normalize_related_files()
    |> Enum.flat_map(fn open_file ->
      project_memory
      |> ProjectMemory.refs_for_path(relative_selected_file(root_path, open_file))
      |> Enum.map(&mark_open_file_ref/1)
    end)
  end

  defp mark_open_file_ref(ref) do
    %{ref | metadata: Map.put(ref.metadata, :source, :open_file)}
  end

  defp normalize_related_files(related_files) when is_list(related_files) do
    related_files
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end

  defp normalize_related_files(_related_files), do: []

  defp normalize_related_file_specs(related_file_specs) when is_list(related_file_specs) do
    related_file_specs
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn spec ->
      case Map.get(spec, :path) || Map.get(spec, "path") do
        path when is_binary(path) ->
          [
            %{
              path: Path.expand(path),
              relationship:
                Map.get(spec, :relationship) || Map.get(spec, "relationship") || "related",
              included?: Map.get(spec, :included?) || Map.get(spec, "included?") || false,
              functions: Map.get(spec, :functions) || Map.get(spec, "functions") || []
            }
          ]

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(& &1.path)
  end

  defp normalize_related_file_specs(_related_file_specs), do: []

  defp related_file_paths(related_files, []), do: related_files

  defp related_file_paths(_related_files, related_file_specs),
    do: Enum.map(related_file_specs, & &1.path)

  defp relativize_related_file_specs(root_path, related_file_specs) do
    Enum.map(related_file_specs, fn spec ->
      %{spec | path: relative_selected_file(root_path, spec.path)}
    end)
  end

  defp relative_selected_file(_root_path, nil), do: nil

  defp relative_selected_file(root_path, selected_file) when is_binary(selected_file) do
    selected_file
    |> Path.expand()
    |> Path.relative_to(Path.expand(root_path))
  end

  defp context_files(%ContextPack{} = pack) do
    pack.refs
    |> Enum.map(& &1.path)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.map(&%{path: &1, content: ""})
  end
end
