defmodule Llm.ProjectRootTest do
  use ExUnit.Case, async: true

  doctest Llm.ProjectRoot

  setup do
    root = Path.join(System.tmp_dir!(), "llm_project_root_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp project(path) do
    File.mkdir_p!(path)
    File.write!(Path.join(path, "mix.exs"), "# project")
    path
  end

  test "finds the directory holding mix.exs", %{root: root} do
    project(root)
    lib = Path.join(root, "lib")
    File.mkdir_p!(lib)

    assert Llm.ProjectRoot.find(lib) == root
  end

  test "takes the topmost mix.exs, not the nearest", %{root: root} do
    project(root)
    child = project(Path.join([root, "apps", "core"]))
    file = Path.join([child, "lib", "core.ex"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "defmodule Core do\nend\n")

    assert Llm.ProjectRoot.find(file) == root
  end

  test "accepts a file path as well as a directory", %{root: root} do
    project(root)
    file = Path.join(root, "mix.exs")

    assert Llm.ProjectRoot.find(file) == root
  end

  test "returns nil with no mix.exs above the path", %{root: root} do
    File.mkdir_p!(root)

    assert Llm.ProjectRoot.find(root) == nil
  end

  describe "find_or/2" do
    test "falls back when there is no project above the path", %{root: root} do
      File.mkdir_p!(root)

      assert Llm.ProjectRoot.find_or(root, root) == root
    end

    test "prefers the found root over the fallback", %{root: root} do
      project(root)
      lib = Path.join(root, "lib")
      File.mkdir_p!(lib)

      assert Llm.ProjectRoot.find_or(lib, lib) == root
    end
  end
end
