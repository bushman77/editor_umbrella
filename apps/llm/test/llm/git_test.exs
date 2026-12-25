defmodule Llm.GitTest do
  use ExUnit.Case, async: true

  setup do
    root = Path.join(System.tmp_dir!(), "llm_git_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp git!(root, args) do
    {_out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    :ok
  end

  defp repo!(root) do
    git!(root, ["init", "--initial-branch", "trunk"])
    git!(root, ["config", "user.email", "test@example.com"])
    git!(root, ["config", "user.name", "Test"])
    File.write!(Path.join(root, "a.txt"), "one\n")
    git!(root, ["add", "a.txt"])
    git!(root, ["commit", "-m", "first"])
    root
  end

  describe "repository?/1" do
    test "false for a plain directory", %{root: root} do
      refute Llm.Git.repository?(root)
    end

    test "true once git init has run", %{root: root} do
      repo!(root)
      assert Llm.Git.repository?(root)
    end
  end

  describe "status/2" do
    test "reports the branch and a clean tree", %{root: root} do
      repo!(root)

      assert {:ok, status} = Llm.Git.status(root)
      assert status.branch == "trunk"
      refute status.dirty?
      assert status.dirty_files == []
    end

    test "reports modified and untracked files", %{root: root} do
      repo!(root)
      File.write!(Path.join(root, "a.txt"), "two\n")
      File.write!(Path.join(root, "b.txt"), "new\n")

      assert {:ok, status} = Llm.Git.status(root)
      assert status.dirty?

      by_path = Map.new(status.dirty_files, &{&1.path, &1.status})
      assert by_path["a.txt"] == "M"
      assert by_path["b.txt"] == "??"
    end

    test "errors rather than raising outside a repository", %{root: root} do
      assert {:error, _reason} = Llm.Git.status(root)
    end
  end

  describe "status_or_nil/2" do
    test "gives the bare map a request field wants", %{root: root} do
      repo!(root)

      assert %{branch: "trunk", dirty?: false} = Llm.Git.status_or_nil(root)
    end

    test "nil outside a repository, without invoking git", %{root: root} do
      assert Llm.Git.status_or_nil(root) == nil
    end

    test "nil for a nil root" do
      assert Llm.Git.status_or_nil(nil) == nil
    end
  end

  describe "parse_dirty_files/1" do
    test "splits the two status columns from the path" do
      assert Llm.Git.parse_dirty_files(" M lib/a.ex\n?? lib/b.ex\n") == [
               %{status: "M", path: "lib/a.ex"},
               %{status: "??", path: "lib/b.ex"}
             ]
    end

    test "reports a line it cannot split as untracked rather than dropping it" do
      assert Llm.Git.parse_dirty_files("weird\n") == [%{status: "??", path: "weird"}]
    end

    test "empty output means nothing changed" do
      assert Llm.Git.parse_dirty_files("") == []
    end
  end
end
