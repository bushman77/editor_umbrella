defmodule Editor.ProjectRootTest do
  use ExUnit.Case, async: true

  doctest Editor.ProjectRoot

  setup do
    root = Path.join(System.tmp_dir!(), "project_root_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp project(path) do
    File.mkdir_p!(path)
    File.write!(Path.join(path, "mix.exs"), "# project")
    path
  end

  describe "find/1" do
    test "a directory that is itself a project", %{root: root} do
      project(root)

      assert Editor.ProjectRoot.find(root) == root
    end

    test "walks up from a file inside the project", %{root: root} do
      project(root)
      nested = Path.join([root, "lib", "deep"])
      File.mkdir_p!(nested)
      file = Path.join(nested, "thing.ex")
      File.write!(file, "defmodule Thing do\nend\n")

      assert Editor.ProjectRoot.find(file) == root
    end

    test "an umbrella child resolves to the umbrella, not the child", %{root: root} do
      project(root)
      child = project(Path.join([root, "apps", "core"]))
      file = Path.join([child, "lib", "core.ex"])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "defmodule Core do\nend\n")

      assert Editor.ProjectRoot.find(file) == root,
             "stopping at the child would drop sibling apps' buffers"
    end

    test "sibling apps of one umbrella share a root", %{root: root} do
      project(root)
      core = project(Path.join([root, "apps", "core"]))
      combat = project(Path.join([root, "apps", "combat"]))

      assert Editor.ProjectRoot.find(core) == Editor.ProjectRoot.find(combat)
    end

    test "no mix.exs anywhere is nil, not a guess", %{root: root} do
      plain = Path.join(root, "notes")
      File.mkdir_p!(plain)

      assert Editor.ProjectRoot.find(plain) == nil
    end

    test "nil in, nil out" do
      assert Editor.ProjectRoot.find(nil) == nil
    end

    test "a path that does not exist is nil rather than a crash", %{root: root} do
      assert Editor.ProjectRoot.find(Path.join(root, "nope/at/all")) == nil
    end
  end
end
