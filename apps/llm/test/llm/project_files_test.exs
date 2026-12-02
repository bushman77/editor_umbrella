defmodule Llm.ProjectFilesTest do
  use ExUnit.Case, async: true

  alias Llm.ProjectFiles

  @tag :tmp_dir
  test "lists every eligible file with no count cap and reports skips", %{tmp_dir: root} do
    for i <- 1..230, do: write(root, "lib/m#{i}.ex", "defmodule M#{i}, do: nil")
    write(root, "config/prod.secret.exs", "import Config")
    write(root, "config/config.exs", "import Config")
    write(root, "assets/vendor/lib.js", "x")
    write(root, "assets/js/app.min.js", "x")
    write(root, "assets/package-lock.json", "{}")
    write(root, "deps/dep/lib/dep.ex", "defmodule Dep, do: nil")
    write(root, "lib/huge.ex", String.duplicate("a", 600))

    listing = ProjectFiles.list(root, max_file_bytes: 500)
    relative = Enum.map(listing.files, & &1.relative)

    assert length(relative) == 231
    assert "config/config.exs" in relative
    assert Enum.all?(listing.files, &(is_integer(&1.size) and is_integer(&1.mtime)))

    assert Enum.sort_by(listing.skipped, & &1.relative) == [
             %{relative: "assets/js/app.min.js", reason: :minified},
             %{relative: "assets/package-lock.json", reason: :lock_file},
             %{relative: "assets/vendor/lib.js", reason: :vendored},
             %{relative: "config/prod.secret.exs", reason: :secret},
             %{relative: "lib/huge.ex", reason: :too_large}
           ]

    assert length(ProjectFiles.list(root, max_files: 10).files) == 10
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  @tag :tmp_dir
  test "in a git checkout, .gitignore decides: build output and ignored keys stay out", %{
    tmp_dir: root
  } do
    {_, 0} = System.cmd("git", ["init", "-q", root])
    write(root, ".gitignore", "/certs/\n")
    write(root, "clients/app/.gitignore", "src/target/\n")
    write(root, "lib/tracked.ex", "defmodule Tracked, do: nil")
    write(root, "lib/untracked.ex", "defmodule Untracked, do: nil")
    write(root, "lib/deleted.ex", "defmodule Deleted, do: nil")
    write(root, "clients/app/src/main.js", "let a = 1;")
    write(root, "clients/app/src/target/debug/build.json", "{}")
    write(root, "certs/server.exs", "import Config")
    {_, 0} = System.cmd("git", ["-C", root, "add", "lib/tracked.ex", "lib/deleted.ex"])
    File.rm!(Path.join(root, "lib/deleted.ex"))

    assert ProjectFiles.git_work_tree?(root)

    assert root |> ProjectFiles.list() |> Map.fetch!(:files) |> Enum.map(& &1.relative) == [
             "clients/app/src/main.js",
             "lib/tracked.ex",
             "lib/untracked.ex"
           ]
  end

  @tag :tmp_dir
  test "a folder that an enclosing repository ignores is walked instead", %{tmp_dir: root} do
    # ExUnit's tmp_dir lives under the umbrella's ignored tmp/.
    write(root, "lib/a.ex", "defmodule A, do: nil")

    refute ProjectFiles.git_work_tree?(root)
    assert [%{relative: "lib/a.ex"}] = ProjectFiles.list(root).files
  end
end
