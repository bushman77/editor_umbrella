defmodule Editor.TestEmbeddingProvider do
  @behaviour Llm.Embeddings

  @impl true
  def embed(texts, _opts) do
    vectors =
      Enum.map(texts, fn text ->
        [max(byte_size(text), 1) / 100_000, 1.0]
      end)

    {:ok, vectors}
  end

  @impl true
  def health(_opts), do: {:ok, %{provider: :test, embedding: true, dimensions: 2}}
end
