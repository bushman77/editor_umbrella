defmodule Editor.ProjectIndex.EmbeddingCacheTest do
  use Editor.DataCase, async: false

  alias Editor.ProjectIndex
  alias Editor.ProjectIndex.SourceChunk

  @tag :tmp_dir
  test "reuses unchanged chunk vectors only for the same model and parser", %{tmp_dir: root} do
    File.write!(
      Path.join(root, "PreviewMeshExporter.cs"),
      "public class PreviewMeshExporter {}\n"
    )

    config = [
      enabled: true,
      provider: Editor.TestEmbeddingProvider,
      model: "fixture-model",
      dimensions: 2,
      batch_size: 4,
      concurrency: 1
    ]

    assert {:ok, %{embedding_cache_hits: 0}} =
             ProjectIndex.index_project(root, embedding_config: config)

    first_vector =
      Repo.one!(from c in SourceChunk, where: not is_nil(c.embedding), select: c.embedding)

    assert is_list(first_vector["values"]) and length(first_vector["values"]) == 2

    assert {:ok, %{embedding_cache_hits: 1}} =
             ProjectIndex.index_project(root, embedding_config: config)

    second_vector =
      Repo.one!(from c in SourceChunk, where: not is_nil(c.embedding), select: c.embedding)

    assert second_vector == first_vector

    changed_model = Keyword.put(config, :model, "another-model")

    assert {:ok, %{embedding_cache_hits: 0}} =
             ProjectIndex.index_project(root, embedding_config: changed_model)
  end
end
