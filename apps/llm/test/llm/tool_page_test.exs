defmodule Llm.ToolPageTest do
  use ExUnit.Case, async: true

  alias Llm.ToolRouter
  alias Llm.ToolLoop.Page

  @moduletag :tmp_dir

  defp call(root, tool, args) do
    ToolRouter.with_workspace_root(root, fn ->
      ToolRouter.call(tool, Map.put(args, "root", root))
    end)
  end

  test "reads inclusive line ranges past the initial byte window", %{tmp_dir: root} do
    File.write!(
      Path.join(root, "strip.mjs"),
      String.duplicate("padding\n", 30_000) <> "α\nβ\nend"
    )

    args = %{"path" => "strip.mjs", "start_line" => 30_001, "end_line" => 30_002}

    assert {:ok, %{content: "α\nβ\n", start_line: 30_001, end_line: 30_002, next_line: 30_003}} =
             call(root, "editor_read_file", args)

    assert {:ok, %{content: "end", truncated: false}} =
             call(root, "editor_read_file", %{"path" => "strip.mjs", "start_line" => 30_003})

    assert {:error, %{error: "invalid_line_range"}} =
             call(root, "editor_read_file", %{args | "end_line" => 3})

    assert {:error, %{error: "invalid_argument"}} =
             call(root, "editor_read_file", %{args | "start_line" => 0})
  end

  test "JSON pages account for escaping and resume at the first omitted line", %{tmp_dir: root} do
    path = "component.mjs"
    source = Enum.map_join(1..230, fn n -> "const label#{n} = \"αβ γδ\"\n" end)
    File.write!(Path.join(root, path), source)

    pages =
      Stream.unfold(1, fn
        nil ->
          nil

        start ->
          {:ok, raw} = call(root, "editor_read_file", %{"path" => path, "start_line" => start})
          encoded = Page.encode(%{ok: true, result: raw}, 1200)
          assert String.length(encoded) <= 1200
          %{"result" => result} = Jason.decode!(encoded)
          assert result["start_line"] == start
          assert result["returned_bytes"] == byte_size(result["content"])

          if result["truncated"] do
            assert result["next_line"] == result["end_line"] + 1
            assert result["next_line"] > start
          end

          {result["content"], result["next_line"]}
      end)
      |> Enum.take(231)

    assert length(pages) > 1
    assert Enum.join(pages) == source
  end

  test "an oversized search keeps complete matches and reports partial coverage", %{tmp_dir: root} do
    File.write!(Path.join(root, "items.mjs"), String.duplicate("const item = 123\n", 220))
    {:ok, raw} = call(root, "editor_search_workspace", %{"query" => "item"})
    assert raw.count == 200
    encoded = Page.encode(%{ok: true, result: raw}, 1500)
    assert String.length(encoded) <= 1500
    assert %{"result" => page, "note" => note} = Jason.decode!(encoded)
    assert page["truncated"] and note =~ "partial"
    assert page["count"] == length(page["matches"])
    assert List.last(page["matches"])["line"] == page["count"]
  end

  test "a byte limit resumes at the first incomplete line", %{tmp_dir: root} do
    File.write!(Path.join(root, "a.mjs"), "abc\ndef\nghi")
    args = %{"path" => "a.mjs", "max_bytes" => 6}
    assert {:ok, %{content: "abc\n", next_line: 2}} = call(root, "editor_read_file", args)

    assert {:ok, %{content: "def\n", next_line: 3}} =
             call(root, "editor_read_file", Map.put(args, "start_line", 2))
  end

  test "a file list cut by either limit can be resumed without losing entries", %{tmp_dir: root} do
    for i <- 1..510, do: File.touch!(Path.join(root, "module_#{i}.mjs"))
    assert {:ok, %{count: 500, next_entry: 501} = raw} = call(root, "editor_list_files", %{})
    encoded = Page.encode(%{ok: true, result: raw}, 1500)
    assert String.length(encoded) <= 1500
    %{"result" => page} = Jason.decode!(encoded)
    assert page["count"] > 0 and page["count"] < 500
    assert page["next_entry"] == page["count"] + 1

    {:ok, rest} =
      call(root, "editor_list_files", %{"start_entry" => page["next_entry"], "max_entries" => 510})

    assert Enum.map(page["files"], & &1["path"]) ++ Enum.map(rest.files, & &1.path) ==
             Enum.sort(File.ls!(root))

    refute rest.truncated
  end
end
