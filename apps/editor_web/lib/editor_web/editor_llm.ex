defmodule EditorWeb.EditorLlm do
  @moduledoc false

  require Logger

  import Phoenix.Component, only: [assign: 3, to_form: 2]

  @tool_chat_max_tokens 4_096

  @type response_segment :: {:text, String.t()} | {:code, String.t(), String.t()}

  @type modal_message :: %{
          id: String.t(),
          role: String.t(),
          content: String.t(),
          pending?: boolean()
        }

  @type related_file_function :: %{
          name: String.t(),
          kind: String.t(),
          spec: String.t() | nil,
          head: String.t(),
          start_line: pos_integer(),
          end_line: pos_integer()
        }

  @type related_file_contract :: %{
          name: String.t(),
          spec: String.t() | nil,
          head: String.t(),
          start_line: pos_integer(),
          end_line: pos_integer()
        }

  @request_assign_keys [
    :cwd,
    :workspace_root,
    :selected_file,
    :related_files,
    :related_file_context_overrides,
    :llm_conversation_id,
    :llm_loading?,
    :cached_open_files,
    :open_tabs,
    :cwd_git_status
  ]

  @spec assign_defaults(term(), String.t()) :: term()
  def assign_defaults(socket, cwd) do
    socket
    |> assign(:llm_modal_open?, false)
    |> assign(:llm_loading?, false)
    |> assign(:llm_response, nil)
    |> assign(:llm_messages, [])
    |> assign(:llm_context, nil)
    |> assign(:llm_error, nil)
    |> assign(:llm_conversation_id, new_conversation_id(cwd))
    |> assign(:llm_pending_question, nil)
    |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))
  end

  @spec reset_conversation(term(), String.t()) :: term()
  def reset_conversation(socket, cwd) do
    socket
    |> assign(:llm_conversation_id, new_conversation_id(cwd))
    |> assign(:llm_messages, [])
    |> assign(:llm_pending_question, nil)
  end

  @spec restore_modal_state(term(), boolean()) :: term()
  def restore_modal_state(socket, modal_open?) do
    assign(socket, :llm_modal_open?, modal_open?)
  end

  @spec apply_updates(term(), map() | keyword()) :: term()
  def apply_updates(socket, updates) when is_map(updates) or is_list(updates) do
    Enum.reduce(updates, socket, fn {key, value}, acc -> assign(acc, key, value) end)
  end

  @doc false
  @spec request_assigns(map()) :: map()
  def request_assigns(assigns) when is_map(assigns) do
    Map.take(assigns, @request_assign_keys)
  end

  @spec prepare_request(map(), String.t() | nil) ::
          {:noop, :loading} | {:error, keyword()} | {:ok, %{socket_updates: keyword()}}
  def prepare_request(assigns, question) do
    trimmed_question = String.trim(question || "")

    cond do
      assigns.llm_loading? ->
        {:noop, :loading}

      trimmed_question == "" ->
        {:error,
         [
           llm_error: "Enter a question.",
           llm_response: nil,
           llm_context: nil,
           llm_form: to_form(%{"question" => question}, as: :llm)
         ]}

      true ->
        {:ok,
         %{
           socket_updates: [
             llm_loading?: true,
             llm_error: nil,
             llm_response: nil,
             llm_context: preview_context(assigns, trimmed_question),
             llm_form: to_form(%{"question" => question}, as: :llm),
             llm_pending_question: trimmed_question
           ]
         }}
    end
  end

  # The engine now lives in Llm.Agent.Runner (apps/llm). This module collects
  # the request — the browsed project root, the shared open-file cache and the
  # socket's state — and hands the runner a plain struct with no LiveView in it.
  # Recording stays here in handle_success for now, so the runner must not
  # record (see record_turn in runner.ex).
  @spec mode_request(term(), String.t()) :: {:trusted | :read_only, String.t()}
  def mode_request("implement", question), do: {:trusted, question}

  def mode_request("plan", question) do
    {:read_only,
     "Prepare an implementation plan only. Cite current file paths and lines, " <>
       "then list proposed changes, risks and tests. Do not edit or run commands.\n" <> question}
  end

  def mode_request(_, question), do: {:read_only, question}

  @spec tool_agent_chat(map(), String.t(), String.t() | nil) ::
          {:ok, %{response: String.t() | map(), llm_context: map() | nil}} | {:error, term()}
  def tool_agent_chat(assigns, question, image \\ nil)
      when is_map(assigns) and is_binary(question) do
    root = Editor.ProjectRoot.find(assigns.cwd) || assigns.cwd

    related_context =
      EditorWeb.RelatedContext.format(
        Map.get(assigns, :selected_file),
        related_file_specs(assigns)
      )

    {policy, objective} = mode_request(Map.get(assigns, :llm_mode), question)

    request = %Llm.Agent.Request{
      objective: objective,
      workspace_root: root,
      selected_file: Map.get(assigns, :selected_file),
      git_status: Map.get(assigns, :cwd_git_status),
      related_files: Map.get(assigns, :related_files),
      related_overrides: Map.get(assigns, :related_file_context_overrides, %{}),
      related_context: related_context,
      open_buffers: cached_open_files(root),
      conversation_id: assigns.llm_conversation_id,
      image: image,
      policy: policy,
      max_tokens:
        Llm.Venice.setting(
          :max_tokens,
          min(
            @tool_chat_max_tokens,
            Application.get_env(:llm, :max_tokens, @tool_chat_max_tokens)
          )
        )
    }

    run_agent(request, Llm.backend())
  end

  defp run_agent(request, backend) when backend in [:venice, :cpp] do
    Llm.Agent.Runner.run(request)
  end

  defp run_agent(request, :http) do
    # The model loads on the first request (Llm.ensure_backend_ready/0) and is
    # released when this one finishes, so the editor holds no VRAM between
    # questions -- the running-server equivalent of what `mix bonsai.run` gets
    # from Application.stop(:llm), which a web server cannot do per question.
    # The hold/release pair is counted, so a second tab's question in flight
    # keeps the model alive until it too is done.
    Llm.LlamaServer.hold_for_request()

    try do
      Llm.Agent.Runner.run(request)
    after
      Llm.LlamaServer.release_after_request()
    end
  end

  @spec handle_success(term(), String.t() | nil) :: term()
  def handle_success(socket, response) do
    handle_success(socket, response, socket.assigns.llm_context)
  end

  @spec handle_success(term(), String.t() | nil, term()) :: term()
  def handle_success(socket, response, llm_context) do
    pending_question = socket.assigns.llm_pending_question || ""

    snapshot =
      if pending_question != "" do
        # ToolLoop returns the raw completion map when the model's final
        # message is empty; record_turn only takes text, so store no answer.
        Llm.Conversation.record_turn(
          socket.assigns.llm_conversation_id,
          pending_question,
          if(is_binary(response), do: response),
          socket.assigns.cwd
          |> conversation_attrs(socket.assigns.selected_file)
          |> Map.put(:store_assistant?, true)
        )
      end

    messages =
      case snapshot do
        %{messages: messages} when is_list(messages) -> messages
        _ -> Map.get(socket.assigns, :llm_messages, [])
      end

    socket
    |> assign(:llm_loading?, false)
    |> assign(:llm_response, response)
    |> assign(:llm_messages, messages)
    |> assign(:llm_context, llm_context)
    |> assign(:llm_pending_question, nil)
    |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))
    |> assign(:llm_error, nil)
  end

  @spec handle_failure(term(), :request_failed | :task_crashed, term()) :: term()
  def handle_failure(socket, kind, reason) when kind in [:request_failed, :task_crashed] do
    socket
    |> assign(:llm_loading?, false)
    |> assign(:llm_response, nil)
    |> assign(:llm_context, nil)
    |> assign(:llm_pending_question, nil)
    |> assign(:llm_error, failure_message(kind, reason))
  end

  defp failure_message(:request_failed, {:reasoning_only, "length"}) do
    "The model reached its output limit before answering. Check any changes already made before retrying with a narrower question."
  end

  defp failure_message(:request_failed, reason), do: "LLM request failed: #{inspect(reason)}"
  defp failure_message(:task_crashed, reason), do: "LLM task crashed: #{inspect(reason)}"

  @spec target_label(String.t(), String.t() | nil) :: String.t()
  def target_label(cwd, nil), do: "Folder: #{cwd}"
  def target_label(_cwd, selected_file), do: "File: #{selected_file}"

  @spec history_status_label(map()) :: String.t() | nil
  def history_status_label(%{llm_conversation_id: conversation_id})
      when is_binary(conversation_id) do
    message_count = conversation_message_count(conversation_id)

    if message_count > 0 do
      "History retained • #{message_count} #{pluralize(message_count, "message")}"
    else
      "History retained"
    end
  end

  def history_status_label(_assigns), do: nil

  @spec modal_messages(map()) :: [modal_message()]
  def modal_messages(assigns) when is_map(assigns) do
    assigns
    |> assigned_modal_messages()
    |> maybe_append_pending_message(assigns)
  end

  @spec prompt_stats_label(term()) :: String.t() | nil
  def prompt_stats_label(%{"prompt_stats" => stats} = context) when is_map(stats) do
    estimated_tokens = map_value(stats, :estimated_tokens, 0)
    message_count = map_value(stats, :message_count, 0)

    parts =
      [
        "~#{estimated_tokens} #{pluralize(estimated_tokens, "token")}",
        "#{message_count} #{pluralize(message_count, "message")}"
      ] ++ file_count_stats_parts(context)

    "Prompt: " <> Enum.join(parts, " | ")
  end

  def prompt_stats_label(_context), do: nil

  @code_block_regex ~r/```([a-zA-Z0-9_+-]*)[^\n]*\n(.*?)```/s

  @spec response_segments(String.t() | nil) :: [response_segment()]
  def response_segments(nil), do: []

  def response_segments(response) when is_binary(response) do
    matches = Regex.scan(@code_block_regex, response, return: :index)
    extract_segments(response, matches, 0, [])
  end

  def response_segments(_response), do: []

  defp extract_segments(response, [], offset, segments) do
    text = binary_part(response, offset, byte_size(response) - offset)
    segments = maybe_add_text_segment(segments, text)
    Enum.reverse(segments)
  end

  defp extract_segments(response, [match | rest], offset, segments) do
    [{start, len} | _captured] = match
    text = binary_part(response, offset, start - offset)
    code_block = binary_part(response, start, len)

    [_, language, code] = Regex.run(@code_block_regex, code_block)

    new_segments =
      segments
      |> maybe_add_text_segment(text)
      |> add_code_segment(language, String.trim_trailing(code))

    extract_segments(response, rest, start + len, new_segments)
  end

  defp maybe_add_text_segment(segments, text) do
    if String.trim(text) == "" do
      segments
    else
      [{:text, text} | segments]
    end
  end

  defp add_code_segment(segments, language, code) do
    if String.trim(code) == "" do
      segments
    else
      [{:code, language, code} | segments]
    end
  end

  @spec related_files(map()) :: [String.t()]
  def related_files(%{
        selected_file: selected_file,
        related_files: related_files,
        related_file_context_overrides: overrides
      })
      when is_binary(selected_file) and is_list(related_files) and is_map(overrides) do
    Enum.filter(related_files, &related_file_included?(selected_file, &1, overrides))
  end

  def related_files(%{related_files: related_files}) when is_list(related_files),
    do: related_files

  def related_files(_assigns), do: []

  @spec related_file_specs(map()) :: [map()]
  def related_file_specs(
        %{
          selected_file: selected_file,
          related_files: related_files,
          related_file_context_overrides: overrides
        } = assigns
      )
      when is_binary(selected_file) and is_list(related_files) and is_map(overrides) do
    assigns
    |> related_files()
    |> Enum.map(fn path ->
      %{
        path: path,
        relationship: related_file_reason(selected_file, path),
        included?: true,
        functions: related_file_public_contracts(selected_file, path)
      }
    end)
  end

  def related_file_specs(_assigns), do: []

  @spec related_file_included?(map(), String.t()) :: boolean()
  def related_file_included?(assigns, path) when is_map(assigns) and is_binary(path) do
    related_file_included?(
      Map.get(assigns, :selected_file),
      path,
      Map.get(assigns, :related_file_context_overrides, %{})
    )
  end

  @spec related_file_included?(String.t() | nil, String.t(), map()) :: boolean()
  def related_file_included?(selected_path, path, overrides)
      when is_binary(path) and is_map(overrides) do
    case Map.fetch(overrides, path) do
      {:ok, included?} -> included?
      :error -> strong_related_file?(selected_path, path)
    end
  end

  def related_file_included?(_selected_path, _path, _overrides), do: false

  @spec strong_related_file?(String.t() | nil, String.t()) :: boolean()
  def strong_related_file?(selected_path, path) do
    related_file_reason(selected_path, path) in [
      "uses",
      "used by",
      "uses/used by",
      "test/template"
    ]
  end

  @doc """
  How `path` relates to `selected_path`. Analysis moved to
  `Llm.RelatedContext` so a headless caller can classify files too.
  """
  @spec related_file_reason(String.t() | nil, String.t()) :: String.t()
  defdelegate related_file_reason(selected_path, path), to: Llm.RelatedContext, as: :reason

  @doc "The functions in `path` that `selected_path` calls, with specs and heads."
  @spec related_file_functions(String.t() | nil, String.t()) :: [related_file_function()]
  defdelegate related_file_functions(selected_path, path),
    to: Llm.RelatedContext,
    as: :functions

  @doc "`related_file_functions/2` filtered to the public ones."
  @spec related_file_public_contracts(String.t() | nil, String.t()) :: [related_file_contract()]
  defdelegate related_file_public_contracts(selected_path, path),
    to: Llm.RelatedContext,
    as: :public_contracts

  defp new_conversation_id(cwd) do
    conversation_id = Llm.Conversation.new_id(cwd)
    Llm.Conversation.ensure(conversation_id, project_id: cwd)
    conversation_id
  end

  defp conversation_attrs(cwd, selected_file) do
    %{
      project_id: cwd,
      current_file: selected_file
    }
  end

  # Runs in the LiveView process before the request starts, so a failure
  # here must not take the page down. It is logged with its stacktrace (a
  # defect to fix, not to hide) and the request goes ahead without the
  # related-file preview.
  defp preview_context(assigns, question) when is_map(assigns) and is_binary(question) do
    open_files = open_file_paths_for_agent(assigns)
    related = related_files(assigns)

    %{
      "mode" => if(is_binary(assigns.selected_file), do: "file", else: "folder"),
      "path" => assigns.selected_file || assigns.cwd,
      "question" => question,
      "file_count" => related_file_count(assigns.selected_file, related),
      "open_file_count" => length(open_files),
      "conversation_id" => assigns.llm_conversation_id,
      "recent_message_count" => length(recent_messages(assigns.llm_conversation_id)),
      "prompt_stats" => %{
        estimated_tokens: div(String.length(question), 4),
        message_count: 1
      }
    }
  rescue
    exception ->
      Logger.error(
        "Could not build the LLM context preview; asking without it:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      # Nothing here calls the helpers that may have raised.
      %{
        "mode" => if(is_binary(Map.get(assigns, :selected_file)), do: "file", else: "folder"),
        "path" => Map.get(assigns, :selected_file) || Map.get(assigns, :cwd),
        "question" => question,
        "preview_error" => Exception.message(exception)
      }
  end

  defp related_file_count(nil, related_files), do: length(related_files)
  defp related_file_count(_selected_file, related_files), do: length(related_files) + 1

  defp recent_messages(nil), do: []

  defp recent_messages(conversation_id) when is_binary(conversation_id) do
    Llm.Conversation.recent_messages(conversation_id)
  end

  # Only files inside this project: the cache is shared by every editor
  # session, so another project's open tabs must not reach this prompt.
  # `root` is the browsed project (see the call site), not workspace_root.
  defp cached_open_files(root) do
    root
    |> Editor.OpenFileCache.list_files()
    |> Enum.sort_by(fn opened_file ->
      {if(opened_file.in_focus?, do: 0, else: 1), opened_file.opened_at}
    end)
  end

  defp cached_open_file_paths(assigns) do
    assigns
    |> Map.get(:cached_open_files, [])
    |> Enum.map(fn
      %{path: path} when is_binary(path) -> path
      %{"path" => path} when is_binary(path) -> path
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp open_file_paths_for_context([], open_tabs) do
    open_tabs
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp open_file_paths_for_context(cached_open_file_paths, _open_tabs) do
    cached_open_file_paths
  end

  defp open_file_paths_for_agent(assigns) do
    cached_paths = cached_open_file_paths(assigns)
    open_tabs = Map.get(assigns, :open_tabs, [])

    open_file_paths_for_context(cached_paths, open_tabs)
  end

  defp assigned_modal_messages(%{llm_messages: messages}) when is_list(messages) do
    to_modal_messages(messages)
  end

  defp assigned_modal_messages(assigns), do: stored_modal_messages(assigns)

  defp stored_modal_messages(%{llm_conversation_id: conversation_id})
       when is_binary(conversation_id) do
    case Process.whereis(Llm.Conversation) do
      nil ->
        []

      _pid ->
        conversation_id
        |> Llm.Conversation.recent_messages(48, include_assistant?: true)
        |> to_modal_messages()
    end
  end

  defp stored_modal_messages(_assigns), do: []

  defp to_modal_messages(messages) do
    messages
    |> Enum.with_index()
    |> Enum.map(fn {message, index} ->
      %{
        id: message_dom_id(message, index),
        role: Map.get(message, :role, "user"),
        content: Map.get(message, :content, ""),
        pending?: false
      }
    end)
  end

  defp maybe_append_pending_message(messages, %{
         llm_pending_question: question,
         llm_loading?: true
       })
       when is_binary(question) do
    question = String.trim(question)

    if question == "" do
      messages
    else
      messages ++
        [
          %{
            id: "pending-user-message",
            role: "user",
            content: question,
            pending?: true
          },
          %{
            id: "pending-assistant-message",
            role: "assistant",
            content: "Thinking...",
            pending?: true
          }
        ]
    end
  end

  defp maybe_append_pending_message(messages, _assigns), do: messages

  defp message_dom_id(message, index) do
    role = Map.get(message, :role, "")
    content = Map.get(message, :content, "")

    :crypto.hash(:sha256, "#{index}:#{role}:#{content}")
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  defp parse_response([], current_lines, segments, nil) do
    text = Enum.reverse(current_lines) |> Enum.join("\n")

    if text == "" do
      segments
    else
      [{:text, text} | segments]
    end
  end

  defp parse_response([], current_lines, segments, language) do
    code = Enum.reverse(current_lines) |> Enum.join("\n")
    [{:code, language, code} | segments]
  end

  defp parse_response([line | rest], current_lines, segments, nil) do
    case Regex.run(~r/^```([\w+-]*)\s*$/, line) do
      [_, language] ->
        text = Enum.reverse(current_lines) |> Enum.join("\n")

        new_segments =
          if text == "" do
            segments
          else
            [{:text, text} | segments]
          end

        parse_response(rest, [], new_segments, language)

      nil ->
        parse_response(rest, [line | current_lines], segments, nil)
    end
  end

  defp parse_response([line | rest], current_lines, segments, language) do
    if String.trim(line) == "```" do
      code = Enum.reverse(current_lines) |> Enum.join("\n")
      parse_response(rest, [], [{:code, language, code} | segments], nil)
    else
      parse_response(rest, [line | current_lines], segments, language)
    end
  end

  defp file_count_stats_parts(context) do
    case Map.get(context, "file_count") do
      count when is_integer(count) ->
        ["#{count} #{pluralize(count, "file")}"]

      _ ->
        []
    end
  end

  defp conversation_message_count(conversation_id) do
    case Process.whereis(Llm.Conversation) do
      nil ->
        0

      _pid ->
        conversation_id
        |> Llm.Conversation.recent_messages()
        |> length()
    end
  end

  defp map_value(map, key, default) when is_map(map) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, Atom.to_string(key)) -> Map.get(map, Atom.to_string(key))
      true -> default
    end
  end

  defp map_value(_map, _key, default), do: default

  defp pluralize(1, word), do: word
  defp pluralize(_count, word), do: word <> "s"
end
