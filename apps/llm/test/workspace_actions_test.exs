defmodule Llm.WorkspaceActionsTest do
  use ExUnit.Case, async: false
  alias Llm.{Investigation, ToolRouter, WorkspaceActions}

  @moduletag :tmp_dir

  defp start_action(root, name, args) do
    owner = self()
    ref = make_ref()
    task = Task.async(fn ->
      WorkspaceActions.review(owner, ref, root, fn ->
        tools = WorkspaceActions.tools(ToolRouter.tools())
        call = %{name: name, arguments: Map.put(args, "root", root)}
        Investigation.execute(call, [tools: tools], fn _ -> flunk("unexpected direct dispatch") end)
      end)
    end)
    {ref, task}
  end

  test "no shell or arbitrary interpreter options" do
    assert WorkspaceActions.command?("dotnet", ["build", "tools/a.csproj"])
    assert WorkspaceActions.command?("dotnet", ["tools/bin/App.dll", "dump-mesh-dto"])
    assert WorkspaceActions.command?("python3", ["-m", "pytest"])
    assert WorkspaceActions.command?("npm", ["run", "build"])
    assert WorkspaceActions.command?("cargo", ["check"])
    refute WorkspaceActions.command?("python3", ["-c", "print(1)"])
    refute WorkspaceActions.command?("sh", ["-c", "date"])
    refute WorkspaceActions.command?("mix", ["cmd", "ls"])
    refute WorkspaceActions.command?("dotnet", ["../other.dll"])
    refute WorkspaceActions.command?("cargo", ["test", "a\nb"])
  end

  test "no project tasks in read-only mode", %{tmp_dir: root} do
    WorkspaceActions.review(self(), make_ref(), root, fn ->
      tools = WorkspaceActions.tools(ToolRouter.tools())
      assert Enum.any?(tools, &(&1.function.name == "editor_project_task"))
      refute Enum.any?(tools, &(&1.function.name in ~w(editor_delete_path editor_move_path mix_run)))
      call = %{name: "editor_project_task", arguments: %{}}
      assert %{ok: false} = Investigation.execute(call, [tools: tools, read_only: true], fn _ -> flunk() end)
    end)
    refute WorkspaceActions.active?()
  end

  test "preview, apply, undo and refuse stale undo", %{tmp_dir: root} do
    path = Path.join(root, "a.py")
    File.write!(path, "one\n")
    args = %{"path" => "a.py", "search" => "one", "replace" => "two"}
    {ref, task} = start_action(root, "editor_patch_file", args)
    assert_receive {:review_request, ^ref, pid, id, :edit, ^root, diff}, 3000
    assert diff =~ "+two"
    assert File.read!(path) == "one\n"
    send(pid, {:review_decision, id, :allow})
    assert %{ok: true} = Task.await(task)
    assert_receive {:edit_applied, ^ref, undo}
    assert File.read!(path) == "two\n"
    assert :ok = WorkspaceActions.rollback(undo)
    assert File.read!(path) == "one\n"
    File.write!(path, "manual change")
    assert {:error, :file_changed} = WorkspaceActions.rollback(undo)
    assert File.read!(path) == "manual change"
  end

  test "changed or declined writes are never applied", %{tmp_dir: root} do
    path = Path.join(root, "a.cs")
    for decision <- [:deny, :allow] do
      File.write!(path, "initial")
      {ref, task} = start_action(root, "editor_write_file", %{"path" => "a.cs", "content" => "new"})
      assert_receive {:review_request, ^ref, pid, id, :edit, ^root, _}, 3000
      File.write!(path, "external")
      send(pid, {:review_decision, id, decision})
      assert %{ok: false} = Task.await(task)
      assert File.read!(path) == "external"
    end
  end

  test "rejects traversal and symlinks", %{tmp_dir: root} do
    File.ln_s!("missing", Path.join(root, "link"))
    for name <- ["../outside", "/tmp/example", "link", ".git/config"] do
      {_, task} = start_action(root, "editor_write_file", %{"path" => name, "content" => "new"})
      assert %{ok: false} = Task.await(task)
    end
    refute_received {:review_request, _, _, _, _, _, _}
  end

  test "approved Python process gets literal argv and project root", %{tmp_dir: root} do
    File.write!(Path.join(root, "probe.py"), "import os,sys\nprint(os.getcwd(),sys.argv[1])\n")
    args = %{"program" => "python3", "args" => ["probe.py", "a b; echo text"]}
    {ref, task} = start_action(root, "editor_project_task", args)
    assert_receive {:review_request, ^ref, pid, id, :command, ^root, _}, 3000
    send(pid, {:review_decision, id, :allow})
    assert %{ok: true, result: %{"passed" => true, "output" => output}} = Task.await(task, 10_000)
    assert String.trim(output) == root <> " a b; echo text"
  end
end
