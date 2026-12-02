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
end
