defmodule Llm.ToolContinuationTest do
  @moduledoc """
  A truncated tool result must tell the model what it got and how to get the
  rest, and following that instruction must reach new content and end with a
  page that says it is complete.

  Every assertion goes through the normal tool path:
  `ToolRouter.call/2` -> `ToolLoop.annotate_tool_result/2` -> `Page.encode/3`,
  which is what `ToolLoop.append_tool_results/4` does for every tool call.
  """

  use ExUnit.Case, async: true

  alias Llm.ToolLoop
  alias Llm.ToolLoop.Page
  alias Llm.ToolRouter

  @moduletag :tmp_dir

  # The limit a real tool result is measured against never drops below
  # Llm.Budget's floor, so pages are measured against that floor here.
  @limit 2_000

  # One git page is bounded at 20 KB, so a diff page is measured against a
  # limit that can hold it; Page.encode shortens it further otherwise.
  @diff_limit 64_000

  defp call(root, tool, args) do
    ToolRouter.with_workspace_root(root, fn ->
      ToolRouter.call(tool, Map.put(args, "root", root))
    end)
  end

  # Exactly what the model receives for one tool call.
  defp model_sees(root, tool, args, limit) do
    {:ok, raw} = call(root, tool, args)

    %{ok: true, result: raw}
    |> ToolLoop.annotate_tool_result(tool)
    |> Page.encode(limit, tool)
    |> then(fn encoded ->
      assert String.length(encoded) <= limit, "page of #{tool} exceeded the limit"
      Jason.decode!(encoded)
    end)
  end

  # Follows the continuation the way the model is told to: same arguments,
  # cursor replaced, until a page reports completion.
  defp follow(root, tool, args, cursor, collect, limit \\ @limit) do
    Stream.unfold(1, fn
      nil ->
        nil

      position ->
        page = model_sees(root, tool, Map.put(args, cursor, position), limit)
        {page, next_cursor(page)}
    end)
    |> Enum.to_list()
    |> then(fn pages -> {pages, Enum.flat_map(pages, collect)} end)
  end

  # The whole diff, assembled through the tool itself.
  defp read_all(root) do
    Stream.unfold(1, fn
      nil ->
        nil

      start ->
        {:ok, page} = call(root, "editor_git_diff", %{"start_line" => start})
        {page, page.next_line}
    end)
    |> Enum.to_list()
    |> then(fn pages ->
      %{
        content: Enum.map_join(pages, & &1.content),
        total_lines: List.last(pages).total_lines
      }
    end)
  end

  defp next_cursor(%{"result" => %{"complete" => true}}), do: nil
  defp next_cursor(%{"result" => %{"next_entry" => next}}) when is_integer(next), do: next
  defp next_cursor(%{"result" => %{"next_line" => next}}) when is_integer(next), do: next

  describe "directory listings" do
    setup %{tmp_dir: root} do
      names = for n <- 1..6, do: "renderer_component_#{n}.ex"
      for name <- names, do: File.write!(Path.join(root, name), "defmodule R do\nend\n")
      %{names: Enum.sort(names)}
    end

    test "a six-file listing cut into two-entry pages returns all six exactly once",
         %{tmp_dir: root, names: names} do
      args = %{"max_entries" => 2}

      {pages, files} =
        follow(root, "editor_list_files", args, "start_entry", fn page ->
          Enum.map(page["result"]["files"], & &1["path"])
        end)

      assert length(pages) == 3
      assert files == names
      assert files == Enum.uniq(files)
    end

    test "each partial page names the next call and the last page reports completion",
         %{tmp_dir: root} do
      {pages, _files} =
        follow(
          root,
          "editor_list_files",
          %{"max_entries" => 2},
          "start_entry",
          & &1["result"]["files"]
        )

      {partial, [final]} = Enum.split(pages, -1)

      for {page, index} <- Enum.with_index(partial) do
        assert page["result"]["complete"] == false
        assert page["result"]["truncated"]
        note = page["note"]
        assert note =~ "editor_list_files"
        assert note =~ "start_entry=#{page["result"]["next_entry"]}"
        assert note =~ "complete=true"
        assert note =~ "entries #{index * 2 + 1}-#{index * 2 + 2}"
      end

      assert final["result"]["complete"] == true
      refute final["result"]["truncated"]
      refute Map.has_key?(final, "note")
    end

    test "a listing the tool returned whole is still paged by the result limit",
         %{tmp_dir: root} do
      # The tool's own max_entries is not the only cut: Page.encode shortens a
      # listing that fits max_entries but not the serialized result limit.
      extra = for n <- 7..60, do: "renderer_component_#{n}.ex"
      for name <- extra, do: File.write!(Path.join(root, name), "defmodule R do\nend\n")
      all = Enum.sort(File.ls!(root))

      {:ok, whole} = call(root, "editor_list_files", %{})
      assert whole.count == length(all)
      refute whole.truncated

      annotated = ToolLoop.annotate_tool_result(%{ok: true, result: whole}, "editor_list_files")
      assert annotated.result.complete == true

      first = Jason.decode!(Page.encode(annotated, @limit, "editor_list_files"))

      assert first["result"]["truncated"]
      assert first["result"]["complete"] == false
      assert first["note"] =~ "start_entry=#{first["result"]["next_entry"]}"
      assert length(first["result"]["files"]) < length(all)

      {pages, files} =
        follow(root, "editor_list_files", %{}, "start_entry", fn page ->
          Enum.map(page["result"]["files"], & &1["path"])
        end)

      assert length(pages) > 1
      assert List.last(pages)["result"]["complete"] == true
      assert files == all
      assert files == Enum.uniq(files)
    end
  end

  describe "text diffs" do
    setup %{tmp_dir: root} do
      path = Path.join(root, "lockfile.txt")
      File.write!(path, "original\n")

      {_, 0} = System.cmd("git", ["init", "-q", root])
      {_, 0} = System.cmd("git", ["-C", root, "add", "-A"])

      {_, 0} =
        System.cmd("git", [
          "-C",
          root,
          "-c",
          "user.email=t@example.com",
          "-c",
          "user.name=test",
          "commit",
          "-qm",
          "init"
        ])

      # A lockfile-sized diff: over the 20 KB page bound, so it needs several
      # pages, exactly like the Cargo.lock diff that was reported cut off.
      File.write!(
        path,
        Enum.map_join(1..1_400, fn n ->
          "dependency_number_#{n} = \"1.0.#{n}\" # pinned by the resolver\n"
        end)
      )

      full = read_all(root)
      %{full_diff: full.content, total_lines: full.total_lines}
    end

    test "a diff split across pages delivers every line, in order, exactly once",
         %{tmp_dir: root, full_diff: full_diff, total_lines: total_lines} do
      {pages, chunks} =
        follow(
          root,
          "editor_git_diff",
          %{},
          "start_line",
          &[&1["result"]["content"]],
          @diff_limit
        )

      assert length(pages) > 2
      assert Enum.join(chunks) == full_diff
      assert List.last(pages)["result"]["end_line"] == total_lines
    end

    test "the final hunk reaches the model and the last page reports completion",
         %{tmp_dir: root, full_diff: full_diff} do
      last_line = full_diff |> String.split("\n", trim: true) |> List.last()

      {pages, _chunks} =
        follow(
          root,
          "editor_git_diff",
          %{},
          "start_line",
          &[&1["result"]["content"]],
          @diff_limit
        )

      final = List.last(pages)

      assert final["result"]["content"] =~ last_line
      assert final["result"]["complete"] == true
      refute final["result"]["truncated"]
      refute Map.has_key?(final, "note")
    end

    test "every partial diff page gives the exact next call", %{tmp_dir: root} do
      {pages, _chunks} =
        follow(
          root,
          "editor_git_diff",
          %{},
          "start_line",
          &[&1["result"]["content"]],
          @diff_limit
        )

      for page <- Enum.drop(pages, -1) do
        result = page["result"]
        assert result["complete"] == false
        assert result["next_line"] == result["end_line"] + 1
        assert page["note"] =~ "editor_git_diff"
        assert page["note"] =~ "start_line=#{result["next_line"]}"
        assert page["note"] =~ "lines #{result["start_line"]}-#{result["end_line"]}"
      end
    end

    test "a diff that fits in one page is reported complete with no continuation",
         %{tmp_dir: root} do
      page = model_sees(root, "editor_git_diff", %{"start_line" => 1_395}, @diff_limit)

      assert page["result"]["complete"] == true
      refute page["result"]["truncated"]
      assert page["result"]["next_line"] == nil
      refute Map.has_key?(page, "note")
    end
  end

  describe "compaction" do
    test "an older round keeps the continuation after its content is dropped",
         %{tmp_dir: root} do
      for n <- 1..120, do: File.write!(Path.join(root, "module_#{n}.ex"), "x\n")

      {:ok, raw} = call(root, "editor_list_files", %{"max_entries" => 100})

      content =
        %{ok: true, result: raw}
        |> ToolLoop.annotate_tool_result("editor_list_files")
        |> Jason.encode!()

      message = %{
        role: "tool",
        name: "editor_list_files",
        tool_call_id: "call_1",
        content: content
      }

      {_status, [compacted], report} =
        Llm.ToolLoop.Compaction.fit([message],
          budget: 1,
          counter: &Llm.Budget.estimate_tokens/1,
          prefix_length: 0
        )

      assert report.compacted_results == 1
      assert String.length(compacted.content) < String.length(content)
      assert compacted.content =~ "start_entry=101"
      assert compacted.content =~ "editor_list_files"
    end
  end
end
