defmodule Editor.ProjectRoot do
  @moduledoc """
  The project a path belongs to, found by walking up to `mix.exs`.

  Moved to `Llm.ProjectRoot` so a Mix task resolves a root the same way the
  editor does; this remains as the editor-facing name and delegates there.
  See `Llm.ProjectRoot` for why the topmost `mix.exs` wins.
  """

  @doc """
  The outermost directory at or above `path` holding a `mix.exs`, or `nil`.

  `path` may be a file or a directory; a file simply has no `mix.exs` beside
  it under that name and the walk continues to its directory.

      iex> Editor.ProjectRoot.find(nil)
      nil
  """
  @spec find(String.t() | nil) :: String.t() | nil
  defdelegate find(path), to: Llm.ProjectRoot
end
