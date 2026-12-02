defmodule Editor.ProjectIndex.Run do
  @moduledoc "One full or incremental indexing run."
  use Ecto.Schema

  schema "index_runs" do
    field :project_index_id, :id
    field :kind, :string
    field :status, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :files_seen, :integer, default: 0
    field :files_changed, :integer, default: 0
    field :files_failed, :integer, default: 0
    field :error, :string

    timestamps(type: :utc_datetime_usec)
  end
end
