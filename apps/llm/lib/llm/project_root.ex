defmodule Llm.ProjectRoot do
  @moduledoc """
  The project a path belongs to, found by walking up to `mix.exs`.

  A client's starting path says little about what is being worked on. The
  editor mounts with `File.cwd!/0` -- the directory the server happened to be
  launched from -- and a Mix task starts wherever it was invoked. Browsing or
  invoking from a subdirectory leaves the real project behind, and anything
  filtering by that path then discards the files actually in play.

  Walking up answers "which project is this in?" without consulting the
  launch directory at all.

  The *topmost* `mix.exs` wins, not the first one found. In an umbrella,
  `apps/core/lib/core.ex` sits under both `apps/core/mix.exs` and the
  umbrella's own; stopping at the child would drop every sibling app, so the
  whole umbrella is one project here. That also matters for tool clamping: a
  headless run started inside `apps/llm` would otherwise be unable to read a
  sibling app at all.

  Lives in `apps/llm` so every client -- LiveView, Mix task, anything else --
  resolves a root the same way. `Editor.ProjectRoot` delegates here.
  """

  @doc """
  The outermost directory at or above `path` holding a `mix.exs`, or `nil`.

  `path` may be a file or a directory; a file simply has no `mix.exs` beside
  it under that name and the walk continues to its directory.

      iex> Llm.ProjectRoot.find(nil)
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

  @doc """
  `find/1`, falling back to `path` itself when no `mix.exs` is above it.

  Callers that need *a* root rather than an answer about one -- request
  builders, tool clamping -- want this.

      iex> Llm.ProjectRoot.find_or(nil, "/tmp")
      "/tmp"
  """
  @spec find_or(String.t() | nil, String.t()) :: String.t()
  def find_or(path, fallback) when is_binary(fallback) do
    find(path) || fallback
  end

  # Deepest first, up to the filesystem root.
  defp ancestors(path) do
    parent = Path.dirname(path)

    if parent == path, do: [path], else: [path | ancestors(parent)]
  end

  defp project?(dir), do: File.regular?(Path.join(dir, "mix.exs"))
end
