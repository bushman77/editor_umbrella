defmodule Editor.ProjectIndex.IndexedFile do
  @moduledoc "One eligible file: its hash, stats, analysis status and diagnostics."
  use Ecto.Schema

  schema "indexed_files" do
    field :project_index_id, :id
    field :path, :string
    field :language, :string
    field :sha256, :string
    field :size, :integer
    field :mtime, :integer
    field :line_count, :integer
    field :status, :string
    field :diagnostics, {:array, :map}, default: []
    field :analyzer_version, :integer
    field :analyzed_at, :utc_datetime_usec
  end
end
