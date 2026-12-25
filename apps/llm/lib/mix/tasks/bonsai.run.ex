defmodule Mix.Tasks.Bonsai.Run do
  @shortdoc "Run a headless development assignment through the local LLM agent"

  @moduledoc """
  Executes a prompt file (or an inline question) through Llm.Agent.Runner —
  the same engine the editor's Ask LLM uses, with no browser or LiveView.

  ## Usage (from the editor_umbrella root)

      mix bonsai.run path/to/prompt.md
      mix bonsai.run --question "Explain this project" --workspace ~/SpaceNova

  ## Prompt file format

  YAML front-matter (a flat `key: value` subset), then Markdown sections.
  The `Objective` section becomes the assignment; `Relevant files` and
  `Constraints` are appended to it as instructions.

      ---
      workspace: ~/SpaceNova
      policy: read_only
      max_output: 4096
      ---

      # Objective
      Investigate the Groundside orbital flight event mismatch.

      # Relevant files
      - apps/core/lib/core/world/ai3d_doors.ex

      # Constraints
      - Preserve existing functionality.
      - Do not commit or push.

  Front-matter keys: `workspace`, `policy` (read_only|guarded|trusted),
  `max_output`. Unrecognised keys are reported and ignored.
  """

  use Mix.Task

  alias Llm.Agent.Request
  @requirements ["app.start"]
  @known_keys ~w(workspace policy max_output)

  @impl Mix.Task
  @spec run([String.t()]) :: any()
  def run(args) do
    Mix.Task.run("app.start")

    parser_opts = [
      question: :string,
      workspace: :string,
      policy: :string,
      max_output: :integer
    ]

    {opts, positional, _invalid} = OptionParser.parse(args, strict: parser_opts)

    case positional do
      [path] ->
        run_prompt_file(path, opts)

      [] ->
        case opts[:question] do
          question when is_binary(question) -> run_inline(question, opts)
          _ -> Mix.raise("Usage: mix bonsai.run <prompt.md> | mix bonsai.run --question \"...\"")
        end

      [_ | _] ->
        Mix.raise("Give exactly one prompt file path.")
    end
  end

  defp run_prompt_file(path, opts) do
    case File.read(Path.expand(path)) do
      {:ok, content} ->
        {front_matter, body} = split_front_matter(content)
        report_unknown_keys(front_matter)

        objective = build_objective(body)
        run_request(objective, front_matter, opts)

      {:error, reason} ->
        Mix.raise("Could not read #{path}: #{inspect(reason)}")
    end
  end

  defp run_inline(question, opts) do
    run_request(String.trim(question), %{}, opts)
  end

  # -- Request assembly -------------------------------------------------------

  defp run_request(objective, front_matter, opts) do
    workspace =
      opts[:workspace] || front_matter_value(front_matter, "workspace") || File.cwd!()

    workspace = Path.expand(workspace)

    unless File.dir?(workspace) do
      Mix.raise("Workspace is not a directory: #{workspace}")
    end

    max_tokens = opts[:max_output] || int_value(front_matter_value(front_matter, "max_output"))

    policy =
      (opts[:policy] || front_matter_value(front_matter, "policy") || "trusted")
      |> String.to_existing_atom()
      |> validate_policy()

    request = %Request{
      objective: objective,
      workspace_root: workspace,
      policy: policy,
      max_tokens: max_tokens,
      # One-shot run: no conversation history, nothing recorded.
      conversation_id: nil,
      open_buffers: [],
      related_files: nil,
      related_overrides: %{}
    }

    Mix.shell().info("Workspace: #{workspace}")

    Mix.shell().info(
      "Policy: #{policy}  (llama-server boots on demand; first run loads the model)"
    )

    case Llm.Agent.Runner.run(request) do
      {:ok, %{response: response}} ->
        print_response(response)

      {:error, reason} ->
        Mix.shell().error("Agent run failed: #{inspect(reason)}")
        exit({:shutdown, 1})
    end

    unless opts[:keep_warm] do
      case Application.stop(:llm) do
        :ok ->
          Mix.shell().info("llm application stopped (llama-server freed).")

        {:error, {:not_started, :llm}} ->
          :ok

        {:error, reason} ->
          Mix.shell().error("Shutdown failed: #{inspect(reason)}")
      end
    end
  end

  defp validate_policy(p) when p in [:read_only, :guarded, :trusted], do: p

  defp validate_policy(p) do
    Mix.raise("Unknown policy #{inspect(p)} — use read_only, guarded or trusted")
  end

  # -- Prompt file parsing ----------------------------------------------------

  defp split_front_matter(content) do
    case String.split(content, ~r/^---\s*$/m, parts: 3) do
      [_empty_or_body, front_matter, body] when is_binary(front_matter) ->
        {parse_front_matter(front_matter), String.trim_leading(body)}

      _ ->
        {%{}, String.trim_leading(content)}
    end
  end

  # Deliberately tiny: flat "key: value" lines only. No YAML dependency,
  # no nesting, no quoting gymnastics — this file is hand-written.
  defp parse_front_matter(front_matter) do
    front_matter
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(String.trim(line), ":", parts: 2) do
        [key, value] -> Map.put(acc, String.trim(key), String.trim(value))
        _ -> acc
      end
    end)
  end

  defp report_unknown_keys(front_matter) do
    front_matter
    |> Map.keys()
    |> Enum.reject(&(&1 in @known_keys))
    |> case do
      [] -> :ok
      unknown -> Mix.shell().info("Ignoring front-matter keys: #{Enum.join(unknown, ", ")}")
    end
  end

  defp front_matter_value(front_matter, key), do: Map.get(front_matter, key)

  defp int_value(nil), do: nil

  defp int_value(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> Mix.raise("max_output must be an integer, got: #{inspect(value)}")
    end
  end

  # Objective section is the assignment; the other named sections are appended
  # as instructions so the model sees files and constraints in the same text.
  defp build_objective(body) do
    sections = split_sections(body)

    objective = Map.get(sections, "objective", "")

    appendix =
      Enum.map_join(["relevant files", "constraints"], "\n\n", fn name ->
        case Map.get(sections, name) do
          nil -> nil
          text -> "## #{String.capitalize(name)}\n#{String.trim(text)}"
        end
      end)
      |> case do
        "" -> ""
        text -> "\n\n" <> text
      end

    String.trim(objective <> appendix)
  end

  defp split_sections(body) do
    body
    |> String.split(~r/^##?\s+/m)
    |> List.foldl(%{}, fn
      "", acc ->
        acc

      chunk, acc ->
        case String.split(chunk, "\n", parts: 2) do
          [title, text] -> Map.put(acc, section_key(title), String.trim_trailing(text))
          [title] -> Map.put(acc, section_key(title), "")
        end
    end)
  end

  defp section_key(title) do
    title |> String.trim() |> String.downcase()
  end

  # -- Output -----------------------------------------------------------------

  defp print_response(response) when is_binary(response) do
    Mix.shell().info(["\n", response, "\n"])
  end

  # ToolLoop returns the raw completion map when the model's final message
  # is empty; show it raw rather than hiding it.
  defp print_response(response) do
    Mix.shell().info(["\n", inspect(response, pretty: true, limit: 50), "\n"])
  end
end
