defmodule Llm.Memory.Hook do
  @moduledoc """
  The one seam between the agent engine and persistent memory.

  `recall_section/1` runs before context assembly; `record/2` runs after the
  tool loop. Both degrade to no-ops on any failure: memory must never block
  a request (narrow, justified rescue boundary — the same isolation rule the
  ask_llm preview and history replay already follow).
  """

  require Logger

  alias Llm.Agent.Request
  alias Llm.Memory.{Episode, Journal}

  @max_section_chars 2_000

  @spec recall_section(Request.t()) :: String.t()
  def recall_section(%Request{} = request) do
    if enabled?() and process_alive?() do
      episodes = Journal.recall(request.workspace_root, request.objective, limit: 5)

      case episodes do
        [] -> ""
        list -> render(list)
      end
    else
      ""
    end
  rescue
    e ->
      Logger.warning("memory recall failed, continuing without it: #{Exception.message(e)}")
      ""
  end

  @spec record(Request.t(), String.t() | map()) :: :ok
  def record(%Request{} = request, response) do
    if enabled?() and process_alive?() do
      episode = %Episode{
        id: episode_id(),
        workspace_root: request.workspace_root,
        objective: request.objective,
        outcome: outcome(response),
        branch: git(request.workspace_root, ["rev-parse", "--abbrev-ref", "HEAD"]),
        commit: git(request.workspace_root, ["rev-parse", "HEAD"]),
        result_excerpt: excerpt(response),
        recorded_at: DateTime.utc_now()
      }

      Journal.record(episode)
    end

    :ok
  rescue
    e ->
      Logger.warning("memory record failed: #{Exception.message(e)}")
      :ok
  end

  defp enabled?, do: Application.get_env(:llm, :memory_enabled, true)
  defp process_alive?, do: Process.whereis(Journal) != nil

  defp outcome(response) when is_binary(response), do: :answered
  # ToolLoop's raw completion map = empty final message; not evidence of a
  # verified result.
  defp outcome(_completion_map), do: :unverified

  defp excerpt(response) when is_binary(response), do: String.slice(response, 0, 500)
  defp excerpt(_), do: nil

  defp episode_id do
    :crypto.strong_rand_bytes(9) |> Base.url_encode64(padding: false)
  end

  # stderr_to_stdout, as every other git call in the umbrella does: without it
  # System.cmd passes git's stderr to the parent, so a workspace that is not a
  # repository prints "fatal: not a git repository" into the server console --
  # twice, once per rev-parse -- for what is an expected, handled outcome.
  defp git(root, args) do
    case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
      {out, 0} -> String.trim_trailing(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp render(episodes) do
    lines = Enum.map_join(episodes, "\n", &render_episode/1)

    """
    === RECENT DEVELOPMENT HISTORY (assignment journal) ===
    Earlier runs by you in this workspace. Context only: re-read current files
    with editor_read_file before relying on anything here, because code may
    have changed since these entries were recorded.

    #{lines}
    """
    |> String.slice(0, @max_section_chars)
  end

  defp render_episode(episode) do
    date = episode.recorded_at |> DateTime.to_date() |> Date.to_iso8601()
    commit = if episode.commit, do: " (#{String.slice(episode.commit, 0, 7)})", else: ""

    objective =
      episode.objective |> String.replace("\n", " ") |> String.slice(0, 160)

    "- #{date}#{commit} [#{episode.outcome}] #{objective}"
  end
end
