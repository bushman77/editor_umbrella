defmodule Editor.ProjectIndex.IndexedModule do
  @moduledoc "A module, protocol or protocol implementation defined in an indexed file."
  use Ecto.Schema

  schema "indexed_modules" do
    field :project_index_id, :id
    field :file_id, :id
    field :name, :string
    field :kind, :string
    field :parent, :string
    field :line, :integer
    field :end_line, :integer
    field :moduledoc, :string
    field :moduledoc_hidden, :boolean, default: false
    field :behaviours, {:array, :string}, default: []
    field :uses, {:array, :string}, default: []
    field :struct_fields, {:array, :string}
    field :types, {:array, :map}, default: []
    field :completeness, :string
  end
end
