defmodule Editor.ProjectRoot do
  @moduledoc """
  The project a path belongs to, found by walking up to `mix.exs`.

  The editor's `workspace_root` is `File.cwd!/0` at mount: the directory the
  server happened to be launched from. That says nothing about what is being
  edited. Browsing to another project leaves `workspace_root` behind, and
  anything filtering by it then discards the files actually open -- which is
  how an open buffer stopped reaching the model while the prompt above it
  announced a different root entirely.

  Walking up answers "which project is this in?" without consulting the
  launch directory at all.

  The *topmost* `mix.exs` wins, not the first one found. In an umbrella,
  `apps/core/lib/core.ex` sits under both `apps/core/mix.exs` and the
  umbrella's own; stopping at the child would drop every sibling app's
  buffers, so the whole umbrella is one project here.
  """

  @doc """
  The outermost directory at or above `path` holding a `mix.exs`, or `nil`.

  `path` may be a file or a directory; a file simply has no `mix.exs` beside
  it under that name and the walk continues to its directory.

      iex> Editor.ProjectRoot.find(nil)
      nil
  """
  @spec find(String.t() | nil) :: String.t() | nil
  def find(nil), do: nil

  def find(path) when is_binary(path) do
    path
    |> Path.expand()
    |> ancestors()
    |> Enum.filter(&project?/1)
    |> List.last()
  end

  # Deepest first, up to the filesystem root.
  defp ancestors(path) do
    parent = Path.dirname(path)

    if parent == path, do: [path], else: [path | ancestors(parent)]
  end

  defp project?(dir), do: File.regular?(Path.join(dir, "mix.exs"))
end
