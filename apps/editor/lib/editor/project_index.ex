defmodule Editor.ProjectIndex do
  @moduledoc """
  The persistent project index: modules, functions, references and chunks
  of each indexed workspace, stored in Postgres. Implements
  `Llm.ProjectIndex`, which is how the llm app reads it.

  The files on disk stay the source of truth; this is derived data. Every
  query is scoped to one project root, and a project's rows are deleted
  with it.

  Indexing runs in the background (`start_index/2`) or inline
  (`index_project/2`, see `Editor.ProjectIndex.Indexer`). Each file is
  written in its own transaction, replacing all of its previous rows.
  """

  @behaviour Llm.ProjectIndex

  import Ecto.Query

  alias Editor.ProjectIndex.IndexedFile
  alias Editor.ProjectIndex.IndexedModule
  alias Editor.ProjectIndex.IndexedProject
  alias Editor.ProjectIndex.IndexedSymbol
  alias Editor.ProjectIndex.Indexer
  alias Editor.ProjectIndex.SourceChunk
  alias Editor.ProjectIndex.SourceReference
  alias Editor.Repo

  # Bump when the tables' meaning changes; older indexes are rebuilt.
  @schema_version 2
  @insert_batch 500
  @registry Editor.ProjectIndex.Registry
  @task_supervisor Editor.ProjectIndex.TaskSupervisor

  @doc "Version of the index layout."
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc "PubSub topic for a root's indexing progress."
  @spec topic(String.t()) :: String.t()
  def topic(root), do: "project_index:" <> Path.expand(root)

  # -- indexing ---------------------------------------------------------------

  @doc "Indexes `root` in the calling process. See `Editor.ProjectIndex.Indexer.run_full/2`."
  @spec index_project(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def index_project(root, opts \\ []), do: Indexer.run_full(Path.expand(root), opts)

  @doc "The `Llm.ProjectIndex` port's name for `index_project/2` with defaults."
  @impl Llm.ProjectIndex
  @spec build_index(String.t()) :: {:ok, map()} | {:error, term()}
  def build_index(root), do: index_project(root, [])

  @doc """
  Indexes `root` under the editor's supervisor. One run per root at a time;
  progress is broadcast on `topic/1`.
  """
  @spec start_index(String.t(), keyword()) :: {:ok, pid()} | {:error, :already_running}
  def start_index(root, opts \\ []) do
    root = Path.expand(root)

    if running?(root) do
      {:error, :already_running}
    else
      Task.Supervisor.start_child(@task_supervisor, fn ->
        case Registry.register(@registry, root, nil) do
          {:ok, _owner} -> Indexer.run_full(root, opts)
          {:error, {:already_registered, _pid}} -> :already_running
        end
      end)
    end
  end

  @doc "True while a background run for `root` is in progress."
  @spec running?(String.t()) :: boolean()
  # Registry drops a finished run's entry asynchronously, so only a live
  # owner counts.
  def running?(root) do
    @registry
    |> Registry.lookup(Path.expand(root))
    |> Enum.any?(fn {pid, _value} -> Process.alive?(pid) end)
  end

  @doc "Deletes a project's index and everything in it."
  @spec delete_project(String.t()) :: :ok
  def delete_project(root) do
    Repo.delete_all(from p in IndexedProject, where: p.root_path == ^Path.expand(root))
    :ok
  end

  @doc false
  @spec ensure_project(String.t()) :: IndexedProject.t()
  def ensure_project(root) do
    now = DateTime.utc_now()

    Repo.insert!(
      %IndexedProject{
        root_path: root,
        status: "pending",
        schema_version: @schema_version,
        analyzer_version: Llm.SourceAnalysis.analyzer_version(),
        inserted_at: now,
        updated_at: now
      },
      on_conflict: {:replace, [:updated_at]},
      conflict_target: :root_path,
      returning: true
    )
  end

  @doc false
  @spec update_project(IndexedProject.t(), map()) :: IndexedProject.t()
  def update_project(%IndexedProject{} = project, attrs) do
    project
    |> Ecto.Changeset.change(Map.put(attrs, :updated_at, DateTime.utc_now()))
    |> Repo.update!()
  end

  @doc false
  # Replaces everything stored for one file, in one transaction.
  @spec write_file(IndexedProject.t(), Editor.ProjectIndex.FileIndex.payload()) :: :ok
  def write_file(%IndexedProject{id: project_id}, payload) do
    path = payload.file.path

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.delete_all(
          from f in IndexedFile, where: f.project_index_id == ^project_id and f.path == ^path
        )

        {1, [%{id: file_id}]} =
          Repo.insert_all(IndexedFile, [Map.put(payload.file, :project_index_id, project_id)],
            returning: [:id]
          )

        owned = %{project_index_id: project_id, file_id: file_id}

        module_ids =
          payload.modules
          |> Enum.map(&Map.merge(&1, owned))
          |> insert_batches(IndexedModule, returning: [:id, :name])
          |> Map.new(&{&1.name, &1.id})

        payload.symbols
        |> Enum.map(&(&1 |> Map.merge(owned) |> Map.put(:module_id, module_ids[&1.module])))
        |> insert_batches(IndexedSymbol)

        payload.references
        |> Enum.map(&Map.merge(&1, owned))
        |> insert_batches(SourceReference)

        payload.chunks
        |> Enum.map(&(&1 |> Map.take(chunk_fields()) |> Map.merge(owned)))
        |> insert_batches(SourceChunk)

        :ok
      end)

    :ok
  end

  @doc false
  @spec cached_chunk_embeddings(pos_integer(), String.t(), pos_integer(), String.t()) ::
          %{optional(String.t()) => map()}
  def cached_chunk_embeddings(project_id, path, parser_version, embedding_model) do
    with %IndexedFile{id: file_id, analyzer_version: ^parser_version} <-
           Repo.get_by(IndexedFile, project_index_id: project_id, path: path) do
      from(c in SourceChunk,
        where:
          c.file_id == ^file_id and c.embedding_model == ^embedding_model and
            not is_nil(c.embedding),
        select: {c.content_sha256, c.embedding}
      )
      |> Repo.all()
      |> Map.new()
    else
      _ -> %{}
    end
  end

  @doc false
  # Removes files that are no longer eligible (deleted, renamed, now skipped).
  @spec delete_missing_files(IndexedProject.t(), [String.t()]) :: non_neg_integer()
  def delete_missing_files(%IndexedProject{id: project_id}, present_paths) do
    {count, _} =
      Repo.delete_all(
        from f in IndexedFile,
          where: f.project_index_id == ^project_id and f.path not in ^present_paths
      )

    count
  end

  @doc false
  @spec file_counts(IndexedProject.t()) :: %{String.t() => non_neg_integer()}
  def file_counts(%IndexedProject{id: project_id}) do
    from(f in IndexedFile,
      where: f.project_index_id == ^project_id,
      group_by: f.status,
      select: {f.status, count(f.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp insert_batches(rows, schema, opts \\ [])
  defp insert_batches([], _schema, _opts), do: []

  defp insert_batches(rows, schema, opts) do
    rows
    |> Enum.chunk_every(@insert_batch)
    |> Enum.flat_map(fn batch ->
      {_count, returned} = Repo.insert_all(schema, batch, opts)
      returned || []
    end)
  end

  defp chunk_fields,
    do: [
      :module,
      :symbol,
      :start_line,
      :end_line,
      :content,
      :content_sha256,
      :strategy,
      :language,
      :token_estimate,
      :embedding,
      :embedding_model
    ]

  # -- Llm.ProjectIndex ------------------------------------------------------------

  @impl Llm.ProjectIndex
  @spec status(String.t()) :: {:ok, Llm.ProjectIndex.status()} | Llm.ProjectIndex.error()
  def status(root) do
    case get_project(root) do
      nil ->
        {:error, :not_indexed}

      project ->
        {:ok,
         %{
           root: project.root_path,
           status: project.status,
           running?: running?(project.root_path),
           eligible_files: project.eligible_files,
           indexed_files: project.indexed_files,
           failed_files: project.failed_files,
           skipped_files: project.skipped_files,
           modules: count(IndexedModule, project.id),
           symbols: count(IndexedSymbol, project.id),
           chunks: count(SourceChunk, project.id),
           branch: project.branch,
           head_sha: project.head_sha,
           last_indexed_at: project.last_indexed_at,
           last_error: project.last_error
         }}
    end
  end

  @impl Llm.ProjectIndex
  @spec find_module(String.t(), String.t()) ::
          {:ok, [Llm.ProjectIndex.module_hit()]} | Llm.ProjectIndex.error()
  def find_module(root, name) when is_binary(name) do
    with_project(root, fn project_id ->
      from(m in IndexedModule,
        join: f in IndexedFile,
        on: f.id == m.file_id,
        where: m.project_index_id == ^project_id and m.name == ^name,
        order_by: [f.path, m.line],
        select: {m, f.path, f.status}
      )
      |> Repo.all()
      |> Enum.map(&module_hit/1)
    end)
  end

  @impl Llm.ProjectIndex
  @spec find_symbols(String.t(), String.t() | nil, String.t(), non_neg_integer() | nil) ::
          {:ok, [Llm.ProjectIndex.symbol_hit()]} | Llm.ProjectIndex.error()
  def find_symbols(root, module, name, arity) when is_binary(name) do
    with_project(root, fn project_id ->
      from(s in IndexedSymbol,
        join: f in IndexedFile,
        on: f.id == s.file_id,
        where: s.project_index_id == ^project_id and s.name == ^name,
        order_by: [s.module, s.arity],
        select: {s, f.path}
      )
      |> where_module(module)
      |> where_arity(arity)
      |> Repo.all()
      |> Enum.map(&symbol_hit/1)
    end)
  end

  @impl Llm.ProjectIndex
  @spec list_functions(String.t(), String.t()) ::
          {:ok, [Llm.ProjectIndex.symbol_hit()]} | Llm.ProjectIndex.error()
  def list_functions(root, module) when is_binary(module) do
    with_project(root, fn project_id ->
      from(s in IndexedSymbol,
        join: f in IndexedFile,
        on: f.id == s.file_id,
        where: s.project_index_id == ^project_id and s.module == ^module,
        order_by: [f.path, s.def_line, s.name, s.arity],
        select: {s, f.path}
      )
      |> Repo.all()
      |> Enum.map(&symbol_hit/1)
    end)
  end

  @impl Llm.ProjectIndex
  @spec find_references(String.t(), String.t(), String.t() | nil, non_neg_integer() | nil) ::
          {:ok, [Llm.ProjectIndex.reference_hit()]} | Llm.ProjectIndex.error()
  def find_references(root, module, function, arity) when is_binary(module) do
    with_project(root, fn project_id ->
      # (project_index_id, to_module, to_function) is already indexed, so this
      # is the lookup the table was built for.
      from(r in SourceReference,
        join: f in IndexedFile,
        on: f.id == r.file_id,
        where: r.project_index_id == ^project_id and r.to_module == ^module,
        order_by: [f.path, r.line],
        select: {r, f.path}
      )
      |> where_to_function(function)
      |> where_to_arity(arity)
      |> Repo.all()
      |> Enum.map(&reference_hit/1)
    end)
  end

  @impl Llm.ProjectIndex
  @spec hybrid_search(String.t(), String.t(), pos_integer()) ::
          {:ok, [map()]} | Llm.ProjectIndex.error()
  def hybrid_search(root, query, limit)
      when is_binary(query) and is_integer(limit) and limit > 0 do
    with_project(root, fn project_id ->
      chunks =
        from(c in SourceChunk,
          join: f in IndexedFile,
          on: f.id == c.file_id,
          where: c.project_index_id == ^project_id,
          order_by: [f.path, c.start_line],
          limit: 5_000,
          select:
            {map(c, [
               :module,
               :symbol,
               :start_line,
               :end_line,
               :content,
               :content_sha256,
               :language,
               :embedding,
               :embedding_model
             ]), f.path}
        )
        |> Repo.all()
        |> Enum.map(fn {chunk, path} -> Map.put(chunk, :path, path) end)

      config = Application.get_env(:llm, :embeddings, [])

      identity =
        "#{Keyword.get(config, :model, "jina-embeddings-v2-base-code")}:#{Keyword.get(config, :dimensions, 768)}"

      {:ok, ranked, _stats} =
        Llm.HybridSearch.search(query, chunks,
          limit: min(limit, 40),
          embedding_model_identity: identity
        )

      Enum.map(ranked, fn chunk ->
        chunk
        |> Map.put(
          :embedding_cache_hit,
          Map.get(chunk, :embedding_model) == identity and is_map(Map.get(chunk, :embedding))
        )
        |> Map.drop([:embedding])
      end)
    end)
  end

  defp where_module(query, nil), do: query
  defp where_module(query, module), do: where(query, [s], s.module == ^module)

  defp where_to_function(query, nil), do: query
  defp where_to_function(query, function), do: where(query, [r], r.to_function == ^function)

  defp where_to_arity(query, nil), do: query

  # A module-level reference (an alias or a plain mention) records no arity, so
  # filtering by one deliberately drops those: an arity means the caller is
  # asking about a specific function.
  defp where_to_arity(query, arity) when is_integer(arity),
    do: where(query, [r], r.to_arity == ^arity)

  defp where_arity(query, nil), do: query

  defp where_arity(query, arity) when is_integer(arity),
    do: where(query, [s], fragment("? = ANY(?)", ^arity, s.arities))

  defp get_project(root), do: Repo.get_by(IndexedProject, root_path: Path.expand(root))

  defp with_project(root, fun) do
    case get_project(root) do
      nil -> {:error, :not_indexed}
      project -> {:ok, fun.(project.id)}
    end
  end

  defp count(schema, project_id) do
    Repo.aggregate(from(r in schema, where: r.project_index_id == ^project_id), :count)
  end

  defp module_hit({%IndexedModule{} = module, path, file_status}) do
    %{
      name: module.name,
      kind: module.kind,
      path: path,
      line: module.line,
      end_line: module.end_line,
      moduledoc: module.moduledoc,
      behaviours: module.behaviours,
      uses: module.uses,
      struct_fields: module.struct_fields,
      types: module.types,
      completeness: module.completeness,
      file_status: file_status
    }
  end

  defp reference_hit({%SourceReference{} = reference, path}) do
    %{
      from_module: reference.from_module,
      from_function: reference.from_function,
      to_module: reference.to_module,
      to_function: reference.to_function,
      to_arity: reference.to_arity,
      kind: reference.kind,
      path: path,
      line: reference.line
    }
  end

  defp symbol_hit({%IndexedSymbol{} = symbol, path}) do
    %{
      module: symbol.module,
      name: symbol.name,
      arity: symbol.arity,
      arities: symbol.arities,
      kind: symbol.kind,
      visibility: symbol.visibility,
      clauses: symbol.clauses,
      spec: symbol.spec,
      doc: symbol.doc,
      impl: symbol.impl,
      delegate_to: symbol.delegate_to,
      path: path,
      start_line: symbol.start_line,
      def_line: symbol.def_line,
      end_line: symbol.end_line
    }
  end
end
