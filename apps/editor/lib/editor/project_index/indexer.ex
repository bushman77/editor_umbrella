defmodule Editor.ProjectIndex.Indexer do
  @moduledoc """
  Runs a full index of one project root.

  Files are discovered with `Llm.ProjectFiles` (no file-count cap; skipped
  files are counted with a reason), analysed concurrently with bounded
  concurrency and a per-file timeout, and written one file per transaction
  by the calling process. A file that fails or times out is recorded as
  `failed` and the run continues. Rows for files that are no longer
  eligible are removed.

  The project ends `ready` when every eligible file is indexed (a parse
  error is indexed with line chunks and its diagnostics), `partial` when
  some failed, and `failed` with `last_error` when the run itself crashes.
  """

  require Logger

  alias Editor.ProjectIndex
  alias Editor.ProjectIndex.FileIndex
  alias Editor.ProjectIndex.Run
  alias Editor.Repo

  @default_file_timeout 30_000
  @progress_every 25

  @type opts :: [
          max_concurrency: pos_integer(),
          max_file_bytes: pos_integer(),
          file_timeout: pos_integer(),
          on_progress: (map() -> any())
        ]

  @spec run_full(String.t(), opts()) :: {:ok, map()} | {:error, term()}
  def run_full(root, opts \\ []) do
    root = Path.expand(root)

    if File.dir?(root) do
      project = ProjectIndex.ensure_project(root)
      run = start_run(project, "full")
      project = ProjectIndex.update_project(project, Map.put(git_info(root), :status, "indexing"))

      try do
        result = index_files(project, root, opts)
        finish(project, run, result)
      rescue
        exception ->
          Logger.error(
            "Indexing #{root} failed:\n" <> Exception.format(:error, exception, __STACKTRACE__)
          )

          fail(project, run, Exception.message(exception))
      catch
        :exit, reason ->
          Logger.error("Indexing #{root} exited: #{inspect(reason, limit: 20)}")
          fail(project, run, "exited: #{inspect(reason, limit: 5)}")
      end
    else
      {:error, :not_a_directory}
    end
  end

  defp index_files(project, root, opts) do
    listing = Llm.ProjectFiles.list(root, Keyword.take(opts, [:max_file_bytes]))
    total = length(listing.files)
    progress = Keyword.get(opts, :on_progress, &broadcast(root, &1))
    progress.(%{root: root, phase: :analyzing, done: 0, total: total, failed: 0})

    {done, failed, embedding_cache_hits} =
      listing.files
      |> Task.async_stream(&FileIndex.build/1,
        max_concurrency: max_concurrency(opts),
        timeout: Keyword.get(opts, :file_timeout, @default_file_timeout),
        on_timeout: :kill_task,
        ordered: false,
        zip_input_on_exit: true
      )
      |> Enum.reduce({0, 0, 0}, fn result, {done, failed, embedding_cache_hits} ->
        payload =
          case result do
            {:ok, payload} ->
              payload

            {:exit, {entry, reason}} ->
              FileIndex.failed(
                entry,
                "analysis_exit",
                "Analysis did not finish: #{inspect(reason)}"
              )
          end

        {payload, file_cache_hits} = maybe_embed(payload, project.id, opts)

        :ok = ProjectIndex.write_file(project, payload)
        done = done + 1
        failed = if payload.file.status == "failed", do: failed + 1, else: failed

        if rem(done, @progress_every) == 0,
          do:
            progress.(%{root: root, phase: :analyzing, done: done, total: total, failed: failed})

        {done, failed, embedding_cache_hits + file_cache_hits}
      end)

    removed = ProjectIndex.delete_missing_files(project, Enum.map(listing.files, & &1.relative))
    progress.(%{root: root, phase: :done, done: done, total: total, failed: failed})

    %{
      eligible: total,
      written: done,
      failed: failed,
      embedding_cache_hits: embedding_cache_hits,
      removed: removed,
      skipped: listing.skipped
    }
  end

  defp fail(project, run, message) do
    ProjectIndex.update_project(project, %{status: "failed", last_error: message})
    finish_run(run, %{status: "failed", error: message})
    {:error, {:index_failed, message}}
  end

  defp finish(project, run, result) do
    counts = ProjectIndex.file_counts(project)
    failed = Map.get(counts, "failed", 0)
    indexed = counts |> Map.drop(["failed"]) |> Map.values() |> Enum.sum()

    project =
      ProjectIndex.update_project(project, %{
        status: if(failed == 0, do: "ready", else: "partial"),
        eligible_files: result.eligible,
        indexed_files: indexed,
        failed_files: failed,
        skipped_files: length(result.skipped),
        last_indexed_at: DateTime.utc_now(),
        last_error: nil,
        analyzer_version: Llm.SourceAnalysis.analyzer_version(),
        schema_version: ProjectIndex.schema_version()
      })

    finish_run(run, %{
      status: "finished",
      files_seen: result.eligible,
      files_changed: result.written,
      files_failed: result.failed
    })

    {:ok, Map.merge(result, %{status: project.status, indexed: indexed})}
  end

  defp start_run(project, kind) do
    now = DateTime.utc_now()

    Repo.insert!(%Run{
      project_index_id: project.id,
      kind: kind,
      status: "running",
      started_at: now,
      inserted_at: now,
      updated_at: now
    })
  end

  defp finish_run(run, attrs) do
    now = DateTime.utc_now()

    run
    |> Ecto.Changeset.change(Map.merge(attrs, %{finished_at: now, updated_at: now}))
    |> Repo.update!()
  end

  defp broadcast(root, progress) do
    Phoenix.PubSub.broadcast(
      Editor.PubSub,
      ProjectIndex.topic(root),
      {:project_index_progress, progress}
    )
  end

  defp default_concurrency, do: max(div(System.schedulers_online(), 2), 1)

  defp max_concurrency(opts) do
    requested = max(Keyword.get(opts, :max_concurrency, default_concurrency()), 1)
    config = embedding_config(opts)

    if Keyword.get(config, :enabled, false) do
      min(requested, max(Keyword.get(config, :concurrency, 2), 1))
    else
      requested
    end
  end

  defp maybe_embed(%{chunks: chunks} = payload, project_id, opts) when chunks != [] do
    config = embedding_config(opts)

    if Keyword.get(config, :enabled, false) do
      batch_size = max(Keyword.get(config, :batch_size, 16), 1)
      model = Keyword.get(config, :model, "jina-embeddings-v2-base-code")
      identity = "#{model}:#{Keyword.get(config, :dimensions, 768)}"

      cached =
        ProjectIndex.cached_chunk_embeddings(
          project_id,
          payload.file.path,
          payload.file.analyzer_version,
          identity
        )

      {cached_chunks, missing_chunks} =
        Enum.split_with(chunks, &Map.has_key?(cached, &1.content_sha256))

      reused =
        Enum.map(cached_chunks, fn chunk ->
          Map.merge(chunk, %{embedding: cached[chunk.content_sha256], embedding_model: identity})
        end)

      embedded_missing =
        missing_chunks
        |> Enum.chunk_every(batch_size)
        |> Enum.flat_map(fn batch ->
          texts = Enum.map(batch, &embedding_text(&1, payload.file.path))

          case Llm.Embeddings.embed(texts,
                 enabled: true,
                 provider: Keyword.get(config, :provider, :llama_cpp),
                 model: model,
                 dimensions: Keyword.get(config, :dimensions, 768),
                 timeout: Keyword.get(config, :timeout, 30_000)
               ) do
            {:ok, vectors} when length(vectors) == length(batch) ->
              Enum.zip_with(
                batch,
                vectors,
                &Map.merge(&1, %{embedding: %{"values" => &2}, embedding_model: identity})
              )

            _ ->
              batch
          end
        end)

      positions =
        Map.new(Enum.with_index(chunks), fn {chunk, index} -> {chunk.content_sha256, index} end)

      embedded =
        (reused ++ embedded_missing)
        |> Enum.sort_by(&Map.get(positions, &1.content_sha256, 0))

      {%{payload | chunks: embedded}, length(cached_chunks)}
    else
      {payload, 0}
    end
  rescue
    _ -> {payload, 0}
  end

  defp maybe_embed(payload, _project_id, _opts), do: {payload, 0}

  defp embedding_config(opts),
    do: Keyword.get(opts, :embedding_config, Application.get_env(:llm, :embeddings, []))

  defp embedding_text(chunk, path) do
    [
      "Language: #{chunk.language || "unknown"}",
      "File: #{path}",
      "Module: #{chunk.module || ""}",
      "Symbol: #{chunk.symbol || ""}",
      "Source:\n#{chunk.content}"
    ]
    |> Enum.join("\n")
  end

  # Branch, HEAD and remote, when the root is a git checkout. Read-only git
  # commands; any failure just leaves the fields empty.
  defp git_info(root) do
    %{
      branch: git(root, ["rev-parse", "--abbrev-ref", "HEAD"]),
      head_sha: git(root, ["rev-parse", "HEAD"]),
      repo_url: git(root, ["config", "--get", "remote.origin.url"])
    }
  end

  defp git(root, args) do
    case System.cmd("git", ["-C", root | args], stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      _failed -> nil
    end
  rescue
    _no_git -> nil
  end
end
