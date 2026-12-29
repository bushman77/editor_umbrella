defmodule Llm.ReviewCitationsTest do
  use ExUnit.Case, async: true
  alias Llm.ReviewCitations

  test "recognizes prose, backticks, lists, ranges and canonical locations" do
    text = "application.ex line 4; `router.ex` lines 1, 9; lib/a.ex (lines 1–55); mix.exs:30"

    assert ReviewCitations.scan(text) == [
             ["application.ex:4", "application.ex", "4"],
             ["router.ex:1", "router.ex", "1"],
             ["router.ex:9", "router.ex", "9"],
             ["lib/a.ex:1-55", "lib/a.ex", "1", "55"],
             ["mix.exs:30", "mix.exs", "30"]
           ]

    assert ReviewCitations.scan("start/2 at line 53; line 10") == []
  end

  test "does not interpret member expressions as filenames" do
    assert [] = Llm.ReviewCitations.scan("Glb.Write and lod.Sections are used here.")
    assert [] = Llm.ReviewCitations.scan("lod.Sections:42 is a member reference")

    assert [["src/PreviewMeshExporter.cs:42", "src/PreviewMeshExporter.cs", "42"]] =
             Llm.ReviewCitations.scan("src/PreviewMeshExporter.cs:42")
  end

  test "a recognized citation may still be ambiguous or unread" do
    s = %{memory: %{items: []}, lines: %{{"a/mix.exs", 1} => true, {"b/mix.exs", 1} => true}}

    assert {:ok, text} =
             Llm.Investigation.audit({:ok, "mix.exs line 1; a/mix.exs lines 1–2"}, ledger: s)

    assert text =~ "mix.exs:1 (ambiguous)"
    assert text =~ "a/mix.exs:1-2 (unread)"
  end

  test "final quotes require the exact objective, full path, line and digest" do
    s = %{
      plan: ["Find boot"],
      checked: %{},
      lines: %{{"lib/a.ex", 4} => :crypto.hash(:sha256, "def start do")}
    }

    assert %{1 => _} = ReviewCitations.checkpoints("[O1] lib/a.ex:4 | def start do", s)

    for row <- [
          "[O1] a.ex:4 | def start do",
          "[O2] lib/a.ex:4 | def start do",
          "[O1] lib/a.ex:4 | def stop do",
          "lib/a.ex:4",
          "[O1] lib/a.ex:5 | def start do"
        ] do
      assert ReviewCitations.checkpoints(row, s) == %{}
    end
  end
end
