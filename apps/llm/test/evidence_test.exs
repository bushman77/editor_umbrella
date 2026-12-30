defmodule Llm.EvidenceTest do
  use ExUnit.Case, async: true
  alias SymbrellaCore.Evidence
  alias Llm.Investigation

  @source "defmodule Demo do\n  def save(x), do: Repo.insert(x)\nend\n"
  @path "lib/demo.ex"

  defp page(text, line, size) do
    %{"path" => @path, "start_line" => line, "content" => text, "byte_size" => size}
  end

  defp read(e, text) do
    Evidence.ingest(e, "editor_read_file", page(text, 1, byte_size(text)))
  end

  test "parses declarations and remote calls without a model checkpoint" do
    e = read(Evidence.new(["Check persistence", "Check registration"]), @source)
    r = Evidence.summary(e)
    assert r.verified == 2
    assert r.unresolved == [2]
    assert Enum.any?(r.examples, &(&1.label == "save/1" and &1.line == 2))
    assert Enum.any?(r.examples, &(&1.label == "Repo.insert"))
    assert Evidence.report(e) =~ "do not establish runtime behavior"
  end

  test "disjoint partial reads cannot prove a function definition, contiguous reads can" do
    n = byte_size(@source)
    e = Evidence.new(["save"])
    e = Evidence.ingest(e, "editor_read_file", page("  def save(x), do: Repo.insert(x)\n", 2, n))
    assert Evidence.summary(e).identified == 1
    e = Evidence.ingest(e, "editor_read_file", page("end\n", 3, n))
    assert Evidence.summary(e).verified == 0
    e = Evidence.ingest(e, "editor_read_file", page("defmodule Demo do\n", 1, n))
    assert Evidence.summary(e).verified == 2
    assert Evidence.summary(e).identified == 0
  end

  test "never evaluates source, and ignores quoted code, strings and comments" do
    text = """
    raise "must never run"
    # def fake(), do: :ok
    "def fake(), do: :ok"
    quote do
      def hidden(), do: Repo.insert(1)
    end
    """

    r = Evidence.new(["fake"]) |> read(text) |> Evidence.summary()
    assert r.verified == 0
    assert r.identified == 0
  end

  test "symbol snippets without a byte size do not invalidate a complete read" do
    e = read(Evidence.new(["save"]), @source)
    snippet = page("  def save(x), do: Repo.insert(x)\n", 2, nil)
    e = Evidence.ingest(e, "editor_read_symbol", snippet)
    assert Evidence.summary(e).verified == 2
    assert e.revision == 0
  end

  test "an index location alone cannot establish a definition" do
    symbol = %{"name" => "save", "path" => @path, "start_line" => 2}
    e = Evidence.ingest(Evidence.new(["save"]), "editor_find_symbol", %{"symbols" => [symbol]})
    assert Evidence.summary(e).corroborated == 0
    assert Evidence.summary(read(e, @source)).corroborated == 1
  end

  test "conflicting reference text is explicit and does not discard current code" do
    ref = %{"at" => @path <> ":2", "source" => "def save(x), do: x"}
    e = read(Evidence.new(["save"]), @source)
    e = Evidence.ingest(e, "editor_find_references", %{"references" => [ref]})
    assert Evidence.summary(e).contradicted == ["lib/demo.ex:2"]
    assert Evidence.summary(e).verified == 2
  end

  test "a same-size edit invalidates the earlier syntax" do
    e = read(Evidence.new(["save"]), @source)
    e = read(e, String.replace(@source, "save", "load"))
    r = Evidence.summary(e)
    assert "lib/demo.ex:2" in r.stale
    refute Enum.any?(r.examples, &(&1.label == "save/1"))
  end

  test "test syntax is never evidence that a test passed" do
    e = read(Evidence.new(["tests"]), "test \"saving\" do\n  assert false\nend\n")
    assert [%{kind: :test_declaration}] = Evidence.summary(e).examples
    assert Evidence.report(e) =~ "test outcomes"
  end

  test "multilingual source stays observed until a parser supplies structural facts" do
    source =
      "public byte[] Export() {\n  throw new InvalidDataException(\"No conventional LODs\");\n}\n"

    csharp = %{
      "path" => "PreviewMeshExporter.cs",
      "start_line" => 1,
      "content" => source,
      "byte_size" => byte_size(source)
    }

    e =
      Evidence.ingest(
        Evidence.new(["Why does export fail without conventional LODs?"]),
        "editor_read_file",
        csharp
      )

    assert Evidence.summary(e).observed == 3
    assert Evidence.summary(e).verified == 0

    outline = %{
      "path" => "PreviewMeshExporter.cs",
      "parser" => "tree-sitter-csharp",
      "symbols" => [%{"line" => 1, "kind" => "method_declaration", "name" => "Export"}],
      "candidates" => [%{"line" => 2, "preview" => "throw new InvalidDataException"}]
    }

    e = Evidence.ingest(e, "editor_source_outline", outline)
    assert Enum.any?(Map.values(e.facts), &(&1.kind == :syntax_symbol and &1.status == :verified))
    assert Evidence.summary(e).parsers["PreviewMeshExporter.cs"].accepted == 1
    assert Evidence.summary(e).parsers["PreviewMeshExporter.cs"].rejected == 0

    assert Enum.any?(
             Map.values(e.facts),
             &(&1.kind == :lexical_candidate and &1.status == :identified)
           )

    search = %{
      "chunks" => [
        %{
          "path" => "PreviewMeshExporter.cs",
          "start_line" => 1,
          "end_line" => 3,
          "retrieval" => %{"semantic_rank" => 1}
        }
      ]
    }

    e = Evidence.ingest(e, "editor_hybrid_search", search)
    assert Evidence.summary(e).semantic_candidates == 1

    assert Evidence.summary(e).coverage.fully_read == [
             %{path: "PreviewMeshExporter.cs", lines: "1-3"}
           ]

    assert Evidence.summary(e).coverage.partially_read == []
  end

  test "malformed files and clipped lines never become verified" do
    e = read(Evidence.new(["save"]), "def save(x) do\n")
    assert Evidence.summary(e).verified == 0
    clipped = Map.put(page("def save(", 1, 100), "truncated", true)
    e = Evidence.ingest(Evidence.new(["save"]), "editor_read_file", clipped)
    assert Evidence.summary(e).identified == 0
  end

  test "real ledger gets automatic leads, no phantom fourth line, and no false completion" do
    s = %{
      memory: nil,
      lines: %{},
      sources: [],
      plan: ["Check persistence"],
      seen: MapSet.new(),
      notes: [],
      checked: %{},
      stale: 0,
      recent: [],
      overlaps: 0,
      evidence: Evidence.new(["Check persistence"])
    }

    msg = %{content: Jason.encode!(%{ok: true, result: page(@source, 1, byte_size(@source))})}
    s = Investigation.advance(s, [%{name: "editor_read_file"}], [%{}, msg])
    assert Evidence.summary(s.evidence).verified == 2
    assert s.checked == %{}
    refute Map.has_key?(s.lines, {@path, 4})
    refute Investigation.stop(%{s | plan: ["save"], checked: %{1 => %{}}})
  end
end
