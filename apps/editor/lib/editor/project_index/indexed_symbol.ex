defmodule Editor.ProjectIndex.IndexedSymbol do
  @moduledoc """
  One function (or macro, guard, delegate, callback) by module, name and
  arity, with its clauses, spec, doc and line range.
  """
  use Ecto.Schema

  schema "indexed_symbols" do
    field :project_index_id, :id
    field :file_id, :id
    field :module_id, :id
    field :module, :string
    field :name, :string
    field :arity, :integer
    field :arities, {:array, :integer}, default: []
    field :kind, :string
    field :visibility, :string
    field :clauses, {:array, :map}, default: []
    field :spec, :string
    field :doc, :string
    field :doc_hidden, :boolean, default: false
    field :impl, :string
    field :delegate_to, :string
    field :start_line, :integer
    field :def_line, :integer
    field :end_line, :integer
  end
end
