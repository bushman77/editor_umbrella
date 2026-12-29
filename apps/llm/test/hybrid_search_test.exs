defmodule Llm.HybridSearchTest do
  use ExUnit.Case, async: true

  test "exact path and identifier evidence outrank semantic similarity" do
    exact = %{
      path: "src/PreviewMeshExporter.cs",
      start_line: 20,
      end_line: 29,
      symbol: "Export",
      content: "throw new InvalidDataException(\"No conventional LODs\");",
      embedding: [0.0, 1.0]
    }

    semantic = %{
      path: "src/MaterialBuilder.cs",
      start_line: 4,
      end_line: 9,
      symbol: "BuildMaterials",
      content: "material sections are empty",
      embedding: [1.0, 0.0]
    }

    assert {:ok, [first | _], %{semantic_matches: 2}} =
             Llm.HybridSearch.search("No conventional LODs", [semantic, exact],
               embed: fn _ -> {:ok, [[1.0, 0.0]]} end
             )

    assert first.path == exact.path
    assert first.retrieval.exact_match
  end

  test "semantic failure falls back to exact keyword retrieval" do
    chunk = %{
      path: "src/a.py",
      start_line: 1,
      end_line: 3,
      symbol: "parse",
      content: "raise ValueError('bad token')"
    }

    assert {:ok, [result], %{semantic_error: :offline, semantic_matches: 0}} =
             Llm.HybridSearch.search("bad token", [chunk], embed: fn _ -> {:error, :offline} end)

    assert result.path == chunk.path
  end

  test "duplicate source ranges are removed deterministically" do
    chunk = %{path: "a.ex", start_line: 1, end_line: 2, content: "defmodule A do"}
    assert [result] = Llm.HybridSearch.fuse([chunk, chunk], [], "A", [chunk, chunk])
    assert result.path == "a.ex"
  end

  test "lexical search remains available while vectors from another model are ignored" do
    chunk = %{
      path: "a.cs",
      start_line: 10,
      end_line: 15,
      symbol: "ValidateLods",
      content: "throw new InvalidDataException(\"No conventional LODs\")",
      embedding: [1.0, 0.0],
      embedding_model: "old-model:768"
    }

    assert {:ok, [result], %{semantic_matches: 0}} =
             Llm.HybridSearch.search("No conventional LODs", [chunk],
               embedding_model_identity: "jina-embeddings-v2-base-code:768",
               embed: fn _ -> {:ok, [[0.0, 1.0]]} end
             )

    assert result.path == chunk.path
    assert result.retrieval.keyword_rank == 1
    assert result.retrieval.semantic_rank == nil
  end
end
