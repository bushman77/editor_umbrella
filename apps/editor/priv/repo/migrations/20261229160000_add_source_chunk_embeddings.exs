defmodule Editor.Repo.Migrations.AddSourceChunkEmbeddings do
  use Ecto.Migration

  def change do
    alter table(:source_chunks) do
      # JSONB is the bounded fallback when pgvector is not installed. Chunks
      # are workspace scoped and ranked in Elixir after a bounded SQL fetch.
      add :embedding, :map
      add :embedding_model, :text
    end

    create index(:source_chunks, [:project_index_id, :embedding_model])
  end
end
