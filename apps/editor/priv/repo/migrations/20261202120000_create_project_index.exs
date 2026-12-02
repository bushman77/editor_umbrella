defmodule Editor.Repo.Migrations.CreateProjectIndex do
  use Ecto.Migration

  # Derived data about a workspace's source: every table hangs off
  # project_indexes and goes with it. The files on disk stay the source of
  # truth; these rows can always be dropped and rebuilt.
  def change do
    create table(:project_indexes) do
      add :root_path, :text, null: false
      add :workspace_project_id, references(:workspaces_projects, on_delete: :nilify_all)
      add :repo_url, :text
      add :branch, :text
      add :head_sha, :text
      add :status, :text, null: false, default: "pending"
      add :schema_version, :integer, null: false
      add :analyzer_version, :integer, null: false
      add :eligible_files, :integer, null: false, default: 0
      add :indexed_files, :integer, null: false, default: 0
      add :failed_files, :integer, null: false, default: 0
      add :skipped_files, :integer, null: false, default: 0
      add :last_indexed_at, :utc_datetime_usec
      add :last_error, :text

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:project_indexes, [:root_path])

    create table(:index_runs) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :status, :text, null: false
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :files_seen, :integer, null: false, default: 0
      add :files_changed, :integer, null: false, default: 0
      add :files_failed, :integer, null: false, default: 0
      add :error, :text

      timestamps(type: :utc_datetime_usec)
    end

    create index(:index_runs, [:project_index_id, :started_at])

    create table(:indexed_files) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :path, :text, null: false
      add :language, :text
      add :sha256, :text
      add :size, :bigint
      add :mtime, :bigint
      add :line_count, :integer
      add :status, :text, null: false
      add :diagnostics, {:array, :map}, null: false, default: []
      add :analyzer_version, :integer, null: false
      add :analyzed_at, :utc_datetime_usec, null: false
    end

    create unique_index(:indexed_files, [:project_index_id, :path])

    create table(:indexed_modules) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :file_id, references(:indexed_files, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :kind, :text, null: false
      add :parent, :text
      add :line, :integer
      add :end_line, :integer
      add :moduledoc, :text
      add :moduledoc_hidden, :boolean, null: false, default: false
      add :behaviours, {:array, :text}, null: false, default: []
      add :uses, {:array, :text}, null: false, default: []
      add :struct_fields, {:array, :text}
      add :types, {:array, :map}, null: false, default: []
      add :completeness, :text, null: false
    end

    create index(:indexed_modules, [:project_index_id, :name])
    create index(:indexed_modules, [:file_id])

    create table(:indexed_symbols) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :file_id, references(:indexed_files, on_delete: :delete_all), null: false
      add :module_id, references(:indexed_modules, on_delete: :delete_all)
      add :module, :text, null: false
      add :name, :text, null: false
      add :arity, :integer, null: false
      add :arities, {:array, :integer}, null: false, default: []
      add :kind, :text, null: false
      add :visibility, :text, null: false
      add :clauses, {:array, :map}, null: false, default: []
      add :spec, :text
      add :doc, :text
      add :doc_hidden, :boolean, null: false, default: false
      add :impl, :text
      add :delegate_to, :text
      add :start_line, :integer
      add :def_line, :integer
      add :end_line, :integer
    end

    create index(:indexed_symbols, [:project_index_id, :module, :name, :arity])
    create index(:indexed_symbols, [:project_index_id, :name])
    create index(:indexed_symbols, [:file_id])

    create table(:source_references) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :file_id, references(:indexed_files, on_delete: :delete_all), null: false
      add :from_module, :text
      add :from_function, :text
      add :to_module, :text, null: false
      add :to_function, :text
      add :to_arity, :integer
      add :kind, :text, null: false
      add :line, :integer
    end

    create index(:source_references, [:project_index_id, :to_module, :to_function])
    create index(:source_references, [:file_id])

    create table(:source_chunks) do
      add :project_index_id, references(:project_indexes, on_delete: :delete_all), null: false
      add :file_id, references(:indexed_files, on_delete: :delete_all), null: false
      add :module, :text
      add :symbol, :text
      add :start_line, :integer, null: false
      add :end_line, :integer, null: false
      add :content, :text, null: false
      add :content_sha256, :text, null: false
      add :strategy, :text, null: false
      add :language, :text
      add :token_estimate, :integer
    end

    create index(:source_chunks, [:file_id, :start_line])
    create index(:source_chunks, [:project_index_id, :symbol])
  end
end
