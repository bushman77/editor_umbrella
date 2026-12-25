defmodule Llm.Agent.Context do
  @moduledoc """
  Builds a fully-populated `Llm.Agent.Request` from a workspace path alone.

  The engine moved to `apps/llm`, but collection did not: the editor assembles
  its request from socket assigns, so a Mix task reached the same runner with
  `selected_file`, `git_status` and `related_context` all `nil`. One engine,
  two very different prompts -- the git section vanished entirely, retrieval
  had no anchor file, and the budget silently redistributed because there were
  no buffers to account for. This module is the collection step for clients
  with no socket, and it lives beside the runner so every client can use it.

  What it reproduces:

    * the project root, resolved by walking up to the topmost `mix.exs`
      (`Llm.ProjectRoot`) rather than trusting the invocation directory
    * git branch and dirty files (`Llm.Git`)
    * related files, discovered rather than read off a tab bar, with the
      contracts the selected file calls in each (`Llm.RelatedContext`)
    * the named files as open buffers, read from disk

  The one thing it cannot reproduce is unsaved editor state: real open buffers
  are held by `Editor.OpenFileCache` in the web app's BEAM and may contain
  edits that were never written. Files passed in `:files` are read from disk
  instead, which is as close as a headless run can get, and the prompt says so
  the same way either way.
  """

  alias Llm.Agent.Request

  @doc """
  A request for `objective`, with every field a headless caller can fill.

  Options:

    * `:workspace` - where to work. Defaults to `File.cwd!/0`. The project root
      is resolved from it, so invoking inside `apps/llm` still scopes tools to
      the whole umbrella.
    * `:files` - paths to open as buffers. The first becomes `selected_file`
      unless `:selected_file` says otherwise.
    * `:selected_file` - the anchor file for retrieval and the intent contract.
    * `:related` - discover related files and their contracts. Defaults to
      `true` whenever there is a selected file; analysis reads source, so pass
      `false` to skip it on a large tree.
    * `:policy`, `:max_tokens`, `:max_rounds`, `:conversation_id`, `:image` -
      passed through untouched.

  Returns `{:error, {:not_a_directory, path}}` or `{:error, {:not_a_file, path}}`
  rather than guessing, so a mistyped path fails before a model is loaded.
  """
  @spec build(String.t(), keyword()) :: {:ok, Request.t()} | {:error, term()}
  def build(objective, opts \\ []) when is_binary(objective) and is_list(opts) do
    workspace = Path.expand(Keyword.get(opts, :workspace) || File.cwd!())

    with :ok <- check_directory(workspace),
         {:ok, files} <- expand_files(Keyword.get(opts, :files, [])) do
      root = Llm.ProjectRoot.find_or(workspace, workspace)
      selected_file = selected_file(opts, files)
      specs = related_specs(opts, selected_file, objective, root)

      {:ok,
       %Request{
         objective: objective,
         workspace_root: root,
         selected_file: selected_file,
         git_status: Llm.Git.status_or_nil(root),
         related_files: Enum.map(specs, & &1.path),
         related_overrides: %{},
         related_context: Llm.RelatedContext.format(selected_file, specs),
         open_buffers: Enum.map(files, &buffer(&1, selected_file)),
         conversation_id: Keyword.get(opts, :conversation_id),
         image: Keyword.get(opts, :image),
         policy: Keyword.get(opts, :policy, :trusted),
         max_rounds: Keyword.get(opts, :max_rounds),
         max_tokens: Keyword.get(opts, :max_tokens)
       }}
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp check_directory(path) do
    if File.dir?(path), do: :ok, else: {:error, {:not_a_directory, path}}
  end

  defp expand_files(paths) when is_list(paths) do
    paths
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      if File.regular?(path) do
        {:cont, {:ok, [path | acc]}}
      else
        {:halt, {:error, {:not_a_file, path}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  defp selected_file(opts, files) do
    case Keyword.get(opts, :selected_file) do
      path when is_binary(path) -> Path.expand(path)
      _unset -> List.first(files)
    end
  end

  # Discovery reads and parses source, so it is skippable; with no selected
  # file there is nothing to relate anything to.
  defp related_specs(opts, selected_file, objective, root) do
    if is_binary(selected_file) and Keyword.get(opts, :related, true) do
      Llm.RelatedContext.specs(selected_file, objective, root)
    else
      []
    end
  end

  # Matches Llm.Agent.Request.open_buffer/0, which Llm.Agent.Runner renders
  # into the "Open editor buffers" section.
  defp buffer(path, selected_file) do
    content =
      case File.read(path) do
        {:ok, content} -> content
        {:error, _reason} -> ""
      end

    %{
      path: path,
      content: content,
      in_focus?: path == selected_file,
      byte_size: byte_size(content),
      opened_at: DateTime.utc_now()
    }
  end
end
