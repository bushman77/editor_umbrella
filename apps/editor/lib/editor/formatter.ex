defmodule Editor.Formatter do
  @moduledoc """
  Serialized, crash-safe `mix format` runner.

  Formatting used to run `Mix.Task.run("format", ...)` inside the LiveView that
  saved a file. That had three problems: Mix task state is global, so two
  concurrent saves raced on `Mix.Task.reenable/1`; `Mix` is not shipped in a
  release, so formatting died outside `mix phx.server`; and the unsupervised
  `Task.async` was linked to the LiveView, so a crashed format took the page
  down with it.

  This module owns formatting instead:

    * One `mix format` runs at a time; concurrent saves queue behind it.
    * The work happens in a task under `Editor.Formatter.TaskSupervisor`, so a
      crashed formatter never sends an exit signal to a caller's process.
    * The command is a plain executable (`mix format` by default), so it works
      wherever the `mix` binary exists, release or not.
    * `cd` comes from `Editor.ProjectRoot`, so files inside an umbrella format
      with the umbrella's `.formatter.exs`, not the child app's.

  Callers get exactly one of:

      {:ok, formatted_content}  mix format rewrote the file; this is disk's truth
      {:ok, :skipped}           the extension is not formattable, file untouched
      {:error, message}         formatting failed; the file still holds what was saved

  Call `format/2` from a supervised task (`start_async` in a LiveView, or
  `Task.Supervisor.async_nolink`), never directly in a request-handling process:
  the GenServer serializes work, so the call waits behind other queued jobs.
  """

  use GenServer

  @formattable_extensions ~w(.ex .exs .heex .leex .eex .sface .x .lime)
  @default_format_timeout_ms 30_000

  # Covers queue wait plus one full format run. A single run is capped at
  # `timeout_ms` by Task.yield; the remainder absorbs waiting behind others.
  @call_timeout_ms 120_000

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Formats `path` in place and returns the file's new content.

  The file must already be saved: `mix format` rewrites what is on disk, and
  this module reads it back as the source of truth rather than trusting the
  caller's copy.
  """
  @spec format(String.t(), keyword()) ::
          {:ok, String.t()} | {:ok, :skipped} | {:error, String.t()}
  def format(path, opts \\ []) when is_binary(path) do
    timeout_ms = Keyword.get(opts, :timeout, @default_format_timeout_ms)

    GenServer.call(__MODULE__, {:format, path, timeout_ms}, @call_timeout_ms)
  end

  @doc "True when `mix format` knows how to format files with this extension."
  @spec formattable?(term()) :: boolean()
  def formattable?(path) when is_binary(path) do
    path
    |> Path.extname()
    |> String.downcase()
    |> then(&(&1 in @formattable_extensions))
  end

  def formattable?(_), do: false

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(_opts), do: {:ok, %{}}

  # Blocking here is the serialization: jobs run one at a time, in arrival
  # order. Everything below `run/2` rescues or yields, so this process never
  # crashes and never leaves a caller hanging on an exit.
  @impl true
  def handle_call({:format, path, timeout_ms}, _from, state) do
    {:reply, run(path, timeout_ms), state}
  end

  # ---------------------------------------------------------------------------
  # Job execution
  # ---------------------------------------------------------------------------

  defp run(path, timeout_ms) do
    cond do
      not File.regular?(path) ->
        {:error, "File no longer exists on disk."}

      not formattable?(path) ->
        {:ok, :skipped}

      true ->
        path
        |> working_dir()
        |> format_with_mix(path, timeout_ms)
    end
  end

  # Format against the project the file belongs to so the umbrella's
  # .formatter.exs wins over a child app's, same rule as buffers.
  defp working_dir(path) do
    case Editor.ProjectRoot.find(path) do
      nil -> Path.dirname(path)
      root -> root
    end
  end

  defp format_with_mix(cd, path, timeout_ms) do
    task =
      Task.Supervisor.async_nolink(Editor.Formatter.TaskSupervisor, fn ->
        run_command(command(), cd, [path])
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, _output}} -> read_back(path)
      {:ok, {:error, output}} -> {:error, failure_message(output)}
      {:exit, reason} -> {:error, "mix format crashed: #{Exception.format_exit(reason)}"}
      nil -> {:error, "mix format timed out after #{timeout_ms}ms."}
    end
  end

  # Plain System.cmd: no Mix in this BEAM, no global state, no reenabling.
  defp run_command(command, cd, args) do
    [executable | rest] = command
    {output, status} = System.cmd(executable, rest ++ args, cd: cd, stderr_to_stdout: true)

    if status == 0, do: {:ok, output}, else: {:error, output}
  rescue
    error -> {:error, Exception.message(error)}
  end

  # mix format writes the file itself; disk is the only version worth trusting.
  defp read_back(path) do
    case File.read(path) do
      {:ok, content} ->
        {:ok, content}

      {:error, reason} ->
        {:error, "Formatted the file, but could not reload it: #{:file.format_error(reason)}"}
    end
  end

  defp failure_message(output) do
    output
    |> String.trim()
    |> truncate()
    |> case do
      "" -> "mix format exited with an error."
      message -> message
    end
  end

  defp truncate(message, max_bytes \\ 2_000) do
    if String.length(message) > max_bytes do
      String.slice(message, 0, max_bytes) <> "…"
    else
      message
    end
  end

  defp command do
    Application.get_env(:editor, :formatter_command, ["mix", "format"])
  end
end
