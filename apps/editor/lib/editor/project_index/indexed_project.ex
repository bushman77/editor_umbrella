defmodule Editor.ProjectIndex.IndexedProject do
  @moduledoc "One indexed workspace root and the state of its index."
  use Ecto.Schema

  @statuses ~w(pending indexing ready partial failed)

  @type t :: %__MODULE__{}

  schema "project_indexes" do
    field :root_path, :string
    field :workspace_project_id, :id
    field :repo_url, :string
    field :branch, :string
    field :head_sha, :string
    field :status, :string, default: "pending"
    field :schema_version, :integer
    field :analyzer_version, :integer
    field :eligible_files, :integer, default: 0
    field :indexed_files, :integer, default: 0
    field :failed_files, :integer, default: 0
    field :skipped_files, :integer, default: 0
    field :last_indexed_at, :utc_datetime_usec
    field :last_error, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Statuses a project index can be in."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses
end
