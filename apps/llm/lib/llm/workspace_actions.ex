defmodule Llm.WorkspaceActions do
  @moduledoc """
  Per-request capabilities for an interactive Implement session. All mutations
  and project tasks require a fresh decision from the initiating LiveView.
  Project code runs with the editor user's permissions, not inside a sandbox.
  """
  @task "editor_project_task"
  @edit ~w(editor_patch_file editor_write_file)
  @max_actions 12
  @max_edits 6
  @max_size 524_288
  @commands %{
    "dotnet" => ~w(build test run publish),
    "python3" => ~w(pytest unittest compileall py_compile),
    "cargo" => ~w(build check test fmt clippy),
    "npm" => ~w(test run),
    "node" => ~w(--check --test),
    "go" => ~w(build test vet),
    "mix" => ~w(test compile format),
    "cmake" => ~w(--build -S),
    "ctest" => ~w(--test-dir --output-on-failure),
    "mvn" => ~w(test compile verify),
    "gradle" => ~w(test build check),
    "bash" => ~w(-n)
  }

  @spec review(pid(), reference(), String.t(), (-> result)) :: result when result: var
  def review(owner, ref, root, fun) do
    monitor = Process.monitor(owner)

    Process.put(__MODULE__, %{
      owner: owner,
      ref: ref,
      root: Path.expand(root),
      monitor: monitor,
      actions: 0,
      edits: 0,
      stopped: false
    })

    try do
      fun.()
    after
      Process.demonitor(monitor, [:flush])
      Process.delete(__MODULE__)
      send(owner, {:review_done, ref})
    end
  end

  @spec active?() :: boolean()
  def active?, do: is_map(Process.get(__MODULE__))

  @spec tools([map()]) :: [map()]
  def tools(tools) do
    if active?() do
      schema = %{
        type: "function",
        function: %{
          name: @task,
          description:
            "Request approval for a build, test or diagnostic at workspace root with literal argv, e.g. dotnet build project.csproj, dotnet path/tool.dll probe, python3 -m pytest, npm run build or cargo check. No shell. Check exit_status and termination.",
          parameters: %{
            type: "object",
            properties: %{
              program: %{type: "string", enum: Map.keys(@commands)},
              args: %{type: "array", items: %{type: "string"}, maxItems: 48}
            },
            required: ["program", "args"]
          }
        }
      }

      edits = Enum.filter(tools, &(&1.function.name in @edit))
      [schema] ++ edits ++ Llm.Investigation.read_tools(tools)
    else
      tools
    end
  end

  @spec execute(map(), keyword(), function()) :: map()
  def execute(%{name: name, arguments: args} = call, opts, run) do
    s = Process.get(__MODULE__)
    offered = opts[:tools] || []

    cond do
      not is_map(s) or s.stopped ->
        denied(:review_closed)

      not Llm.ToolRouter.allowed_workspace?(s.root) ->
        denied(:workspace_denied)

      not Enum.any?(offered, &(&1.function.name == name)) ->
        denied(:unavailable)

      name not in @edit and name != @task ->
        if Enum.any?(Llm.Investigation.read_tools(offered), &(&1.function.name == name)),
          do: run.(call),
          else: denied(:unavailable)

      s.actions >= @max_actions ->
        denied(:action_limit)

      name in @edit and s.edits >= @max_edits ->
        denied(:edit_limit)

      true ->
        Process.put(__MODULE__, %{s | actions: s.actions + 1})
        Llm.VeniceRun.tool(name, %{})
        result = if name == @task, do: task(s, args), else: edit(s, name, args)

        case result do
          {:ok, value} -> %{ok: true, result: value}
          {:error, reason} -> denied(reason)
        end
    end
  rescue
    _ -> denied(:action_failed)
  end

  defp denied(reason), do: %{ok: false, error: to_string(reason)}

  defp approve(s, kind, details) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    monitor = s.monitor
    send(s.owner, {:review_request, s.ref, self(), id, kind, s.root, details})

    receive do
      {:review_decision, ^id, :allow} -> {:ok, id}
      {:review_decision, ^id, :deny} -> stop(s, :declined)
      {:DOWN, ^monitor, :process, _, _} -> stop(s, :session_closed)
    after
      180_000 -> stop(s, :approval_expired)
    end
  end

  defp stop(s, reason) do
    Process.put(__MODULE__, %{s | stopped: true})
    send(s.owner, {:review_done, s.ref})
    {:error, reason}
  end

  @spec command?(term(), term()) :: boolean()
  def command?(program, [first | _] = args) when is_map_key(@commands, program) do
    length(args) <= 48 and
      Enum.all?(args, fn arg ->
        is_binary(arg) and byte_size(arg) in 1..1024 and String.valid?(arg) and
          not Regex.match?(~r/[\x00-\x1f\x7f\x{202a}-\x{202e}\x{2066}-\x{2069}]/u, arg)
      end) and allowed?(program, first, args)
  end

  def command?(_, _), do: false

  defp allowed?("python3", "-m", [_, mod | _]),
    do: mod in ~w(pytest unittest compileall py_compile)

  defp allowed?("python3", first, _), do: local_file?(first, ".py")

  defp allowed?("dotnet", first, _),
    do: first in ~w(build test run publish) or local_file?(first, ".dll")

  defp allowed?(program, first, _), do: first in Map.fetch!(@commands, program)

  defp local_file?(path, ext) do
    Path.type(path) == :relative and not String.starts_with?(path, "-") and
      ".." not in Path.split(path) and String.ends_with?(path, ext)
  end

  defp task(s, %{"program" => program, "args" => args}) do
    with true <- command?(program, args),
         executable when is_binary(executable) <- System.find_executable(program),
         true <- File.regular?("/usr/bin/python3"),
         {:ok, id} <- approve(s, :command, Jason.encode!([executable | args], pretty: true)),
         true <- Llm.ToolRouter.allowed_workspace?(s.root) do
      script = Application.app_dir(:llm, "priv/project_task.py")

      port =
        Port.open({:spawn_executable, ~c"/usr/bin/python3"}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          {:cd, String.to_charlist(s.root)},
          {:args, Enum.map(["-I", script, "120", executable | args], &String.to_charlist/1)}
        ])

      try do
        collect(port, s, id, "", false)
      after
        if Port.info(port), do: Port.close(port)
        send(s.owner, {:review_done, s.ref})
      end
    else
      nil -> {:error, :program_not_installed}
      false -> {:error, :unsupported_command_or_missing_python3}
      error -> error
    end
  end

  defp task(_, _), do: {:error, :invalid_command}

  defp collect(port, s, id, data, cancelled) do
    monitor = s.monitor

    receive do
      {^port, {:data, chunk}} when byte_size(data) + byte_size(chunk) <= 200_000 ->
        collect(port, s, id, data <> chunk, cancelled)

      {^port, {:exit_status, 0}} ->
        case Jason.decode(data) do
          {:ok, %{"termination" => reason, "exit_status" => code} = result} ->
            send(s.owner, {:task_result, s.ref, result})

            if cancelled or reason == "cancelled",
              do: stop(s, :cancelled),
              else: {:ok, Map.put(result, "passed", code == 0 and reason == "exited")}

          _ ->
            {:error, :invalid_worker_output}
        end

      {^port, _} ->
        {:error, :worker_failed}

      {:review_decision, ^id, :deny} ->
        Port.command(port, "cancel")
        collect(port, s, id, data, true)

      {:DOWN, ^monitor, :process, _, _} ->
        Port.command(port, "cancel")
        stop(s, :session_closed)
    after
      130_000 -> stop(s, :worker_timeout)
    end
  end

  defp edit(s, name, %{"path" => path} = args) do
    with {:ok, target} <- resolve(s.root, path),
         {:ok, before} <- snapshot(target),
         {:ok, content} <- change(name, args, before),
         true <- text?(content) and before.body != content,
         {:ok, diff} <- preview(before.body || "", content),
         {:ok, _id} <- approve(s, :edit, Jason.encode!(path) <> "\n" <> diff),
         :ok <- replace(s.root, path, before, content) do
      undo = %{
        root: s.root,
        path: path,
        original: before.body,
        current: %{before | body: content}
      }

      Process.put(__MODULE__, %{s | actions: s.actions + 1, edits: s.edits + 1})
      send(s.owner, {:edit_applied, s.ref, undo})
      {:ok, %{path: path, bytes_written: byte_size(content), validation: "pending"}}
    else
      false -> {:error, :unchanged_or_invalid_text}
      error -> error
    end
  end

  defp edit(_, _, _), do: {:error, :invalid_edit}

  defp change("editor_write_file", %{"content" => text}, _), do: {:ok, text}

  defp change("editor_patch_file", %{"search" => from, "replace" => to} = args, %{body: body})
       when is_binary(body) and is_binary(from) and from != "" and is_binary(to) do
    all = args["all"] == true

    case :binary.matches(body, from) do
      [] ->
        {:error, :search_text_not_found}

      [_, _ | _] when not all ->
        {:error, :ambiguous_search_use_more_context}

      matches ->
        if byte_size(body) + length(matches) * (byte_size(to) - byte_size(from)) <= @max_size,
          do: {:ok, String.replace(body, from, to, global: all)},
          else: {:error, :edit_too_large}
    end
  end

  defp change(_, _, _), do: {:error, :invalid_edit}

  defp text?(body) do
    is_binary(body) and byte_size(body) <= @max_size and String.valid?(body) and
      not String.contains?(body, <<0>>)
  end

  defp resolve(root, path) when is_binary(path) and path != "" do
    parts = Path.split(path)

    with true <- Llm.ToolRouter.allowed_workspace?(root),
         true <- Path.type(path) == :relative,
         true <- Enum.all?(parts, &(&1 not in ~w(. .. .git .ssh .env .github))),
         {:ok, %{type: :directory}} <- File.lstat(root) do
      {parents, [base]} = Enum.split(parts, -1)

      Enum.reduce_while(parents, {:ok, root}, fn part, {:ok, dir} ->
        next = Path.join(dir, part)

        case File.lstat(next) do
          {:ok, %{type: :directory}} -> {:cont, {:ok, next}}
          _ -> {:halt, {:error, :unsafe_or_missing_parent}}
        end
      end)
      |> case do
        {:ok, dir} -> {:ok, Path.join(dir, base)}
        error -> error
      end
    else
      _ -> {:error, :unsafe_path}
    end
  end

  defp resolve(_, _), do: {:error, :unsafe_path}

  defp snapshot(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, %{body: nil, mode: 0o644}}

      {:ok, %{type: :regular, size: size, mode: mode, links: 1}} when size <= @max_size ->
        with {:ok, body} <- File.read(path) do
          if text?(body),
            do: {:ok, %{body: body, mode: Bitwise.band(mode, 0o777)}},
            else: {:error, :invalid_text}
        end

      _ ->
        {:error, :unsafe_or_large_file}
    end
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp preview(old, new) do
    dir = Path.join(System.tmp_dir!(), "editor-preview-" <> nonce())

    with :ok <- File.mkdir(dir) do
      try do
        with :ok <- File.chmod(dir, 0o700),
             :ok <- File.write(Path.join(dir, "before"), old),
             :ok <- File.write(Path.join(dir, "after"), new) do
          case System.cmd("/usr/bin/diff", ["-u", "before", "after"], cd: dir) do
            {diff, 1} when byte_size(diff) <= 64_000 -> {:ok, diff}
            {_, 1} -> {:error, :split_into_smaller_patches}
            _ -> {:error, :preview_failed}
          end
        end
      after
        File.rm_rf(dir)
      end
    end
  end

  @doc "Restore the most recent approved edit only if the on-disk content still matches."
  @spec rollback(map()) :: :ok | {:error, atom()}
  def rollback(%{root: root, path: path, current: current, original: original}) do
    replace(root, path, current, original)
  end

  defp replace(root, path, expected, content) do
    with {:ok, target} <- resolve(root, path),
         {:ok, ^expected} <- snapshot(target) do
      if is_nil(content) do
        File.rm(target)
      else
        temp = Path.join(Path.dirname(target), ".editor-" <> nonce())

        try do
          with :ok <- File.write(temp, content, [:exclusive]),
               :ok <- File.chmod(temp, expected.mode),
               {:ok, ^target} <- resolve(root, path),
               {:ok, ^expected} <- snapshot(target) do
            if is_nil(expected.body), do: File.ln(temp, target), else: File.rename(temp, target)
          else
            {:ok, _} -> {:error, :file_changed}
            error -> error
          end
        after
          File.rm(temp)
        end
      end
    else
      {:ok, _} -> {:error, :file_changed}
      error -> error
    end
  end
end
