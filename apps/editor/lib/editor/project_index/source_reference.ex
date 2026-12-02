defmodule Editor.ProjectIndex.SourceReference do
  @moduledoc """
  A statically resolved reference from one module (and function) to another:
  a call, capture, alias, import, require, use, behaviour, delegate, struct
  or plain module mention. Names that cannot be resolved statically are
  file diagnostics, not references.
  """
  use Ecto.Schema

  schema "source_references" do
    field :project_index_id, :id
    field :file_id, :id
    field :from_module, :string
    field :from_function, :string
    field :to_module, :string
    field :to_function, :string
    field :to_arity, :integer
    field :kind, :string
    field :line, :integer
  end
end
