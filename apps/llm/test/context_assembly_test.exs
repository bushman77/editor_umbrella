defmodule Llm.ContextAssemblyTest do
  use ExUnit.Case, async: true

  test "keeps a complete high-relevance method when the model budget can fit it" do
    body = for line <- 1..90, do: ["src/export.cs", line, "implementation detail #{line}"]
    candidate = %{rows: body, score: 100, objectives: [1], source: {:method, 1}}

    unrelated = %{
      rows: [["src/other.cs", 1, "unrelated declaration"]],
      score: 1,
      objectives: [],
      source: :other
    }

    {rows, stats} = Llm.ContextAssembly.assemble([unrelated, candidate], [], 2_000)

    assert length(rows) == 91
    assert ["src/export.cs", 90, "implementation detail 90"] in rows
    assert stats.selected_chunks == 2
    assert stats.objective_ids == [1]
  end

  test "does not select a partial chunk when the complete source unit exceeds budget" do
    candidate = %{
      rows: for(line <- 1..100, do: ["src/a.cs", line, String.duplicate("source ", 30)]),
      score: 10,
      objectives: [1],
      source: :large
    }

    {rows, stats} = Llm.ContextAssembly.assemble([candidate], [], 20)

    assert rows == []
    assert stats.selected_chunks == 0
    assert stats.evidence_tokens == 0
  end

  test "creates a complete C# method chunk after unrelated declarations" do
    path = Path.expand("fixtures/symbrella_v9/PreviewMeshExporter.cs", __DIR__)
    source = File.read!(path)
    chunks = Llm.SourceChunks.chunks(source, nil, language: "csharp")
    exporter = Enum.find(chunks, &(&1.symbol == "Export"))

    assert exporter.strategy == "lexical_symbol"
    assert exporter.start_line <= 110
    assert exporter.content =~ "No conventional LODs"
    assert exporter.content =~ "foreach (var lod in lods)"
    assert exporter.content =~ "return Glb.Write(lods)"
  end
end
