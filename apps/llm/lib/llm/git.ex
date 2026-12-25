defmodule Llm.Git do
  @moduledoc """
  Read-only git facts about a workspace root, for the prompt's git section.

  `Llm.Agent.Runner` renders `=== GIT CONTEXT ===` from
  `Llm.Agent.Request.git_status`, and when that field is `nil` the whole
  section disappears -- including the lines that tell the model the git tools
  exist and that a bare `editor_git_diff` shows only uncommitted work. The
  editor fills the field from its own socket assign; a Mix task had nothing to
  fill it with, so headless runs reached the same engine with the git section
  silently missing. This module is what both of them read.

  Read-only on purpose: nothing here clones, fetches, pulls or writes.
  `Editor.Workspaces.Git` still owns those, and its `status/1` delegates here
  so the two cannot drift.

  Every call runs in a task with a timeout and never raises -- a missing `git`
  binary, a path that is not a repository, or a wedged index all come back as
  `{:error, reason}` so the caller can carry on without a git section rather
  than fail the request.
  """

  @default_timeout 15_000

  @type status :: %{
          branch: String.t(),
          dirty?: boolean(),
          dirty_files: [%{path: String.t(), status: String.t()}]
        }

  @doc """
  Branch, dirty flag and changed files for the repository at `root`.

  Runs git unconditionally, so a `root` that is not a repository comes back as
  the `{:git_error, 128, _}` git itself reports. `Editor.Workspaces.Git.status/1`
  delegates here and callers depend on that shape, so the check belongs to the
  caller, not to this function. `status_or_nil/2` checks first.
  """
  @spec status(String.t(), keyword()) :: {:ok, status()} | {:error, term()}
  def status(root, opts \\ []) when is_binary(root) and is_list(opts) do
    read_status(root, Keyword.get(opts, :timeout, @default_timeout))
  end

  @doc """
  `status/2` reduced to what `Llm.Agent.Request` wants: the map, or `nil`.

  The request field is nullable because a workspace need not be a repository,
  so a caller building a request has no use for the error. Skips git entirely
  when there is no `.git`, which is the common case for a scratch directory.
  """
  @spec status_or_nil(String.t() | nil, keyword()) :: status() | nil
  def status_or_nil(root, opts \\ [])

  def status_or_nil(root, opts) when is_binary(root) do
    with true <- repository?(root),
         {:ok, status} <- status(root, opts) do
      status
    else
      _not_available -> nil
    end
  end

  def status_or_nil(_root, _opts), do: nil

  @doc "True when `root` holds a `.git` directory or gitfile (a worktree)."
  @spec repository?(String.t()) :: boolean()
  def repository?(root) when is_binary(root) do
    git_dir = Path.join(root, ".git")

    File.dir?(git_dir) or File.regular?(git_dir)
  end

  @doc false
  # Behaviour preserved verbatim from Editor.Workspaces.Git, which now
  # delegates here: porcelain v1 is two status columns, a space, then the
  # path, and anything that does not match that shape is reported untracked
  # rather than dropped.
  @spec parse_dirty_files(String.t()) :: [%{path: String.t(), status: String.t()}]
  def parse_dirty_files(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      case line do
        <<status::binary-size(2), " ", path::binary>> ->
          %{status: String.trim(status), path: path}

        path ->
          %{status: "??", path: path}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp read_status(root, timeout) do
    with {:ok, branch_out, 0} <-
           run(root, ["rev-parse", "--abbrev-ref", "HEAD"], timeout),
         {:ok, dirty_out, 0} <- run(root, ["status", "--porcelain"], timeout) do
      {:ok,
       %{
         branch: String.trim(branch_out),
         dirty?: String.trim(dirty_out) != "",
         dirty_files: parse_dirty_files(dirty_out)
       }}
    else
      {:ok, output, status} -> {:error, {:git_error, status, String.trim(output)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run(root, args, timeout) do
    task =
      Task.async(fn ->
        System.cmd("git", args, cd: root, stderr_to_stdout: true)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, status}} -> {:ok, output, status}
      nil -> {:error, :timeout}
      {:exit, reason} -> {:error, {:task_exit, inspect(reason)}}
    end
  rescue
    error -> {:error, {:git_command_failed, Exception.message(error)}}
  end
end
