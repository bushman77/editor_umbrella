defmodule Editor.ProjectIndex.SourceChunk do
  @moduledoc "A retrieval chunk of an indexed file, with its line range and content hash."
  use Ecto.Schema

  schema "source_chunks" do
    field :project_index_id, :id
    field :file_id, :id
    field :module, :string
    field :symbol, :string
    field :start_line, :integer
    field :end_line, :integer
    field :content, :string
    field :content_sha256, :string
    field :strategy, :string
    field :language, :string
    field :token_estimate, :integer
    field :embedding, :map
    field :embedding_model, :string
  end
end
