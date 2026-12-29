defmodule Mix.Tasks.Bonsai.Run do
  @shortdoc "Run a headless development assignment through the local LLM agent"

  @moduledoc """
  Executes a prompt file (or an inline question) through Llm.Agent.Runner —
  the same engine the editor's Ask LLM uses, with no browser or LiveView.

  One model per call: llama-server starts when the request needs it and is
  stopped again when the run ends, so VRAM is only held for the duration of
  the call. `--keep-warm` leaves it up for the next one.

  ## Usage (from the editor_umbrella root)

      mix bonsai.run path/to/prompt.md
      mix bonsai.run --question "Explain this project" --workspace ~/SpaceNova
      mix bonsai.run --model qwen3-4b --question "What does Llm.ToolLoop do?"
      mix bonsai.run --file apps/llm/lib/llm/tool_loop.ex --question "Explain the budget"

  ## Context parity with the editor

  The editor fills its request from socket assigns. This task fills the same
  fields through `Llm.Agent.Context`, so a headless run gets the project root
  (resolved by walking up to the topmost `mix.exs`, not the directory you
  happened to invoke from), the git branch and dirty files, and the related
  files with the contracts the selected file calls in each.

  Open editor buffers are the one thing a headless run cannot have — they are
  unsaved state in the web app's BEAM. `--file` is the stand-in: each one is
  read from disk and presented to the model as an open buffer, and the first
  becomes the selected file unless `--selected-file` says otherwise.

  Discovery reads and parses source, so `--no-related` skips it on a large
  tree.

  ## Prompt file format

  YAML front-matter (a flat `key: value` subset), then Markdown sections.
  The `Objective` section becomes the assignment; `Relevant files` and
  `Constraints` are appended to it as instructions.

      ---
      workspace: ~/SpaceNova
      policy: read_only
      model: qwen3-4b
      files: apps/core/lib/core/world/ai3d_doors.ex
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
  `model`, `files` (comma-separated), `selected_file`, `max_output`.
  Unrecognised keys are reported and ignored. A command-line flag always wins
  over front-matter.
  """

  use Mix.Task

  alias Llm.Agent.Context

  # Deliberately no @requirements: app.start must happen *after* argv is
  # parsed, or the model named by --model has already begun loading.
  @known_keys ~w(workspace policy model files selected_file max_output)

  @parser_opts [
    question: :string,
    workspace: :string,
    file: :keep,
    selected_file: :string,
    policy: :string,
    model: :string,
    max_output: :integer,
    keep_warm: :boolean,
    related: :boolean
  ]

  @impl Mix.Task
  @spec run([String.t()]) :: any()
  def run(args) do
    {opts, positional, invalid} = OptionParser.parse(args, strict: @parser_opts)

    report_invalid(invalid)

    {objective, front_matter} = objective_and_front_matter(positional, opts)

    # Code and config, but nothing started yet: enough to validate the profile
    # name and set it before Llm.Application reads it.
    Mix.Task.run("app.config")
    select_model(opts, front_matter)

    Mix.Task.run("app.start")

    try do
      execute(objective, front_matter, opts)
    after
      unless opts[:keep_warm], do: stop_llm()
    end
  end

  # -- Model selection --------------------------------------------------------

  # LLM_PROFILE is what Llm.Settings.apply(boot?: true) reads at application
  # start, and it already takes precedence over the saved UI profile, so
  # setting it here makes --model win without touching Settings. The point of
  # the flag is that you no longer have to export it in your shell.
  defp select_model(opts, front_matter) do
    case opts[:model] || front_matter_value(front_matter, "model") do
      nil ->
        :ok

      name ->
        unless name in Llm.Profiles.names() do
          Mix.raise("""
          Unknown model profile #{inspect(name)}.

          Available profiles (config/llama.exs):
          #{Enum.map_join(Llm.Profiles.names(), "\n", &("  " <> &1))}
          """)
        end

        System.put_env("LLM_PROFILE", name)
        Mix.shell().info("Model: #{name}")
    end
  end

  # -- Request assembly -------------------------------------------------------

  defp objective_and_front_matter(positional, opts) do
    case positional do
      [path] ->
        case File.read(Path.expand(path)) do
          {:ok, content} ->
            {front_matter, body} = split_front_matter(content)
            report_unknown_keys(front_matter)
            {build_objective(body), front_matter}

          {:error, reason} ->
            Mix.raise("Could not read #{path}: #{inspect(reason)}")
        end

      [] ->
        case opts[:question] do
          question when is_binary(question) -> {String.trim(question), %{}}
          _missing -> Mix.raise(usage())
        end

      [_ | _] ->
        Mix.raise("Give exactly one prompt file path.")
    end
  end

  defp execute(objective, front_matter, opts) do
    workspace =
      Path.expand(
        opts[:workspace] || front_matter_value(front_matter, "workspace") || File.cwd!()
      )

    build_opts = [
      workspace: workspace,
      files: files(opts, front_matter),
      selected_file: opts[:selected_file] || front_matter_value(front_matter, "selected_file"),
      related: Keyword.get(opts, :related, true),
      policy: policy(opts, front_matter),
      max_tokens: opts[:max_output] || int_value(front_matter_value(front_matter, "max_output")),
      conversation_id: nil
    ]

    case Context.build(objective, build_opts) do
      {:ok, request} ->
        announce(request, opts)
        dispatch(request)

      {:error, {:not_a_directory, path}} ->
        Mix.raise("Workspace is not a directory: #{path}")

      {:error, {:not_a_file, path}} ->
        Mix.raise("Not a readable file: #{path}")

      {:error, reason} ->
        Mix.raise("Could not build the request: #{inspect(reason)}")
    end
  end

  defp dispatch(request) do
    case Llm.Agent.Runner.run(request) do
      {:ok, %{response: response}} ->
        print_response(response)

      {:error, reason} ->
        # No exit code: the `after` block still has to stop llama-server, and
        # exiting here used to skip it and leave the model resident.
        Mix.shell().error("\nAgent run failed: #{inspect(reason)}\n")
    end
  end

  defp announce(request, opts) do
    Mix.shell().info("Workspace: #{request.workspace_root}")

    if request.selected_file, do: Mix.shell().info("Selected file: #{request.selected_file}")

    case request.git_status do
      %{branch: branch, dirty_files: dirty} ->
        Mix.shell().info("Git: #{branch} (#{length(dirty)} changed)")

      _none ->
        :ok
    end

    if request.related_files not in [nil, []] do
      Mix.shell().info("Related files: #{length(request.related_files)}")
    end

    if Llm.backend() == :venice do
      Mix.shell().info(
        "Policy: #{request.policy}  (Venice remote inference, #{Application.get_env(:llm, :venice_model)})"
      )
    else
      Mix.shell().info(
        "Policy: #{request.policy}  (llama-server starts on the first request" <>
          if(opts[:keep_warm],
            do: " and is left running)",
            else: " and stops when this run ends)"
          )
      )
    end
  end

  defp files(opts, front_matter) do
    flag_files = for {:file, path} <- opts, do: path

    front_matter_files =
      front_matter
      |> front_matter_value("files")
      |> case do
        nil -> []
        value -> value |> String.split(",") |> Enum.map(&String.trim/1)
      end

    Enum.reject(flag_files ++ front_matter_files, &(&1 == ""))
  end

  defp policy(opts, front_matter) do
    (opts[:policy] || front_matter_value(front_matter, "policy") || "trusted")
    |> cast_policy()
  end

  defp cast_policy(value) when value in ["read_only", "guarded", "trusted"],
    do: String.to_existing_atom(value)

  defp cast_policy(value) do
    Mix.raise("Unknown policy #{inspect(value)} — use read_only, guarded or trusted")
  end

  # -- Shutdown ----------------------------------------------------------------

  defp stop_llm do
    case Application.stop(:llm) do
      :ok ->
        Mix.shell().info("llm application stopped.")

      {:error, {:not_started, :llm}} ->
        :ok

      {:error, reason} ->
        Mix.shell().error("Shutdown failed: #{inspect(reason)}")
    end
  end

  # -- Prompt file parsing ----------------------------------------------------

  defp split_front_matter(content) do
    case String.split(content, ~r/^---\s*$/m, parts: 3) do
      [_empty_or_body, front_matter, body] when is_binary(front_matter) ->
        {parse_front_matter(front_matter), String.trim_leading(body)}

      _no_front_matter ->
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
        _not_a_pair -> acc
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

  defp report_invalid([]), do: :ok

  defp report_invalid(invalid) do
    names = Enum.map_join(invalid, ", ", fn {name, _value} -> name end)
    Mix.shell().error("Ignoring unknown options: #{names}")
  end

  defp front_matter_value(front_matter, key), do: Map.get(front_matter, key)

  defp int_value(nil), do: nil

  defp int_value(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _not_an_integer -> Mix.raise("max_output must be an integer, got: #{inspect(value)}")
    end
  end

  # Objective section is the assignment; the other named sections are appended
  # as instructions so the model sees files and constraints in the same text.
  defp build_objective(body) do
    sections = split_sections(body)

    objective = Map.get(sections, "objective", "")

    appendix =
      ["relevant files", "constraints"]
      |> Enum.map_join("\n\n", fn name ->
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

  defp usage do
    "Usage: mix bonsai.run <prompt.md> | mix bonsai.run --question \"...\""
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
