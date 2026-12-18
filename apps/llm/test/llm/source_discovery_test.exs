defmodule Llm.SourceDiscoveryTest do
  use ExUnit.Case, async: true

  alias Llm.{ContextBuilder, ProjectFiles, ToolLoop, ToolRouter}
  alias Llm.ContextPack.TermRetrieval
  alias Llm.ProjectMemory.Builder

  @moduletag :tmp_dir

  test "both searches can follow a DOM selector through an import to a dynamic label", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "ghost.mjs"), """
    import {ConstructionStrip} from "./strip.mjs"
    new ConstructionStrip(root.querySelector("#construction-strip"))
    """)

    File.write!(Path.join(root, "strip.mjs"), """
    export class ConstructionStrip {
      show(piece) { this.label.textContent = piece.group }
    }
    """)

    for tool <- ["editor_search_workspace", "editor_search_text"] do
      assert %{matches: [%{path: "ghost.mjs", line: 2}]} =
               search(tool, root, "#construction-strip")

      assert %{
               matches: [
                 %{path: "ghost.mjs", line: 1},
                 %{path: "ghost.mjs", line: 2},
                 %{path: "strip.mjs", line: 1}
               ]
             } =
               search(tool, root, "ConstructionStrip")

      assert %{matches: [%{path: "strip.mjs", line: 2}]} = search(tool, root, "piece.group")
      assert %{matches: []} = search(tool, root, "ConstructionStrip", %{"extensions" => ["js"]})

      empty = search(tool, root, "Openings")
      assert empty.matches == []
      assert ToolLoop.annotate_tool_result(%{ok: true, result: empty}).note =~ "selector"
    end
  end

  test "folder context, project memory, retrieval and default search cover the same web sources",
       %{tmp_dir: root} do
    for {ext, language} <- [
          {"mjs", "javascript"},
          {"cjs", "javascript"},
          {"jsx", "jsx"},
          {"mts", "typescript"},
          {"cts", "typescript"},
          {"tsx", "tsx"},
          {"css", "css"},
          {"html", "html"},
          {"eex", "eex"}
        ] do
      File.write!(Path.join(root, "widget." <> ext), "renderWidget")
      assert Llm.ProjectMemory.FileChunk.infer_language("widget." <> ext) == language
      assert Llm.ProjectMemory.FileSummary.infer_language("widget." <> ext) == language
    end

    paths = Enum.sort(File.ls!(root))
    assert Enum.map(ContextBuilder.folder_file_paths_for_prompt(root), &Path.basename/1) == paths

    assert Enum.map(search("editor_search_workspace", root, "renderWidget").matches, & &1.path) ==
             paths

    assert {:ok, memory} = Builder.build(root)
    chunks = TermRetrieval.top_chunks(memory, "renderWidget", limit: 20)
    assert Enum.sort(Enum.map(chunks, & &1.path)) == paths
  end

  test "small context keeps the matching lines and cites the actual excerpt", %{tmp_dir: root} do
    lines = for n <- 1..90, do: "// unrelated line number #{n}"
    source = List.replace_at(lines, 71, "export class ConstructionStrip {}")
    File.write!(Path.join(root, "strip.mjs"), Enum.join(source, "\n"))
    File.write!(Path.join(root, "ghost.mjs"), "import {ConstructionStrip} from './strip.mjs'")

    assert {:ok, text} = Llm.Rag.snippet_context(root, nil, "ConstructionStrip", max_chars: 600)
    assert String.length(text) <= 600
    assert text =~ "FILE: ghost.mjs"
    assert text =~ "export class ConstructionStrip {}"

    [_, first, last, body] =
      Regex.run(~r/FILE: strip.mjs \(lines (\d+)-(\d+)\)\n```javascript\n(.*?)\n```/s, text)

    range = (String.to_integer(first) - 1)..(String.to_integer(last) - 1)
    assert String.split(body, "\n") == Enum.slice(source, range)
  end

  test "minified modules stay out of project memory", %{tmp_dir: root} do
    for ext <- ["mjs", "cjs", "css"],
        do: File.write!(Path.join(root, "vendor.min." <> ext), "blob")

    assert %{files: [], skipped: skipped} = ProjectFiles.list(root)
    assert length(skipped) == 3
    assert Enum.all?(skipped, &(&1.reason == :minified))
  end

  test "a file limit is reported even when there are no matching lines", %{tmp_dir: root} do
    for i <- 1..2_001, do: File.touch!(Path.join(root, "piece#{i}.js"))
    partial = search("editor_search_workspace", root, "missing")
    assert partial.truncated
    assert ToolLoop.annotate_tool_result(%{ok: true, result: partial}).note =~ "partial"
  end

  defp search(tool, root, query, extra \\ %{}) do
    ToolRouter.with_workspace_root(root, fn ->
      {:ok, result} = ToolRouter.call(tool, Map.merge(%{"root" => root, "query" => query}, extra))
      result
    end)
  end
end
