defmodule EditorWeb.EditorLive do
  use EditorWeb, :live_view

  require Logger

  alias EditorWeb.WorkspaceProjects
  alias Editor.Workspaces
  alias EditorWeb.EditorLlm
  alias EditorWeb.LlmImage
  alias EditorWeb.EditorState
  alias EditorWeb.SettingsMenu
  alias EditorWeb.EditorWorkspace, as: Workspace

  import EditorWeb.EditorWorkspace,
    only: [
      ensure_within_workspace: 2,
      ensure_workspace_file: 2,
      matching_file_paths: 2,
      related_search_root: 3
    ]

  @indent_px 14

  @impl true
  def mount(_params, _session, socket) do
    workspace_root = Path.expand(File.cwd!())
    connect_params = get_connect_params(socket) || %{}

    if connected?(socket) do
      Editor.OpenFileCache.subscribe()
    end

    stored_folder_path =
      case connect_params do
        %{"stored_folder_path" => path} when is_binary(path) -> path
        _ -> nil
      end

    stored_file_path =
      case connect_params do
        %{"stored_file_path" => path} when is_binary(path) -> path
        _ -> nil
      end

    stored_llm_modal_open =
      case connect_params do
        %{"stored_llm_modal_open" => "true"} -> true
        _ -> false
      end

    cwd =
      stored_folder_path
      |> normalize_path(workspace_root)
      |> validate_cwd(workspace_root, workspace_root)

    socket =
      socket
      |> base_assigns(workspace_root, cwd)
      |> LlmImage.init()
      |> maybe_restore_selected_file(stored_file_path)
      |> restore_llm_state(stored_llm_modal_open)
      |> SettingsMenu.check_status()

    {:ok, socket}
  end

  @impl true
  def handle_event("show_sidebar_mode", %{"mode" => "files"}, socket) do
    {:noreply, assign(socket, :sidebar_mode, :files)}
  end

  def handle_event("show_sidebar_mode", %{"mode" => "projects"}, socket) do
    {:noreply, assign(socket, :sidebar_mode, :projects)}
  end

  def handle_event("show_sidebar_mode", %{"mode" => "conversations"}, socket) do
    {:noreply, assign(socket, :sidebar_mode, :conversations)}
  end

  @impl true
  def handle_event("select_llm_conversation", %{"id" => conversation_id}, socket) do
    conversation =
      socket.assigns.cwd
      |> Llm.Conversation.list_for_project()
      |> Enum.find(&(&1.id == conversation_id))

    case conversation do
      nil ->
        {:noreply, socket}

      conversation ->
        {:noreply,
         socket
         |> LlmImage.clear()
         |> assign(:llm_conversation_id, conversation.id)
         |> assign(:llm_messages, Map.get(conversation, :messages, []))
         |> assign(:llm_response, latest_assistant_message(conversation))
         |> assign(:llm_context, nil)
         |> assign(:llm_error, nil)
         |> assign(:llm_pending_question, nil)}
    end
  end

  @impl true
  def handle_event("open_path", %{"explorer" => %{"folder_path" => folder_path}}, socket) do
    path = normalize_path(folder_path, socket.assigns.cwd)

    socket =
      socket
      |> assign(:form, to_form(%{"folder_path" => path}, as: :explorer))
      |> clear_editor()

    case load_entries_result(path, socket.assigns.workspace_root) do
      {:ok, entries} ->
        {:noreply,
         socket
         |> assign(:cwd, path)
         |> assign(:entries, entries)
         |> reset_llm_conversation(path)
         |> assign(:error_message, nil)
         |> maybe_fetch_git_status(path)}

      {:error, message} ->
        {:noreply, assign(socket, :error_message, message)}
    end
  end

  @impl true
  def handle_event("toggle_dir", %{"path" => path}, socket) do
    case toggle_directory(socket.assigns.entries, path, socket.assigns.workspace_root) do
      {:ok, entries} ->
        {:noreply,
         socket
         |> assign(:entries, entries)
         |> assign(:error_message, nil)}

      {:error, message} ->
        {:noreply, assign(socket, :error_message, message)}
    end
  end

  @impl true
  def handle_event("show_folder_context_menu", %{"path" => path, "x" => x, "y" => y}, socket) do
    normalized_path = normalize_path(path, socket.assigns.cwd)

    if context_folder?(socket, normalized_path) do
      {:noreply,
       socket
       |> assign(:file_context_menu, nil)
       |> assign(:folder_context_menu, %{
         path: normalized_path,
         x: normalize_menu_coordinate(x),
         y: normalize_menu_coordinate(y)
       })
       |> assign(:new_folder_form, to_form(%{"name" => ""}, as: :folder_action))
       |> assign(:new_file_form, to_form(%{"name" => ""}, as: :file_action))
       |> assign(:error_message, nil)}
    else
      {:noreply, assign(socket, :folder_context_menu, nil)}
    end
  end

  @impl true
  def handle_event("show_file_context_menu", %{"path" => path, "x" => x, "y" => y}, socket) do
    normalized_path = normalize_path(path, socket.assigns.cwd)

    if context_file?(socket, normalized_path) do
      {:noreply,
       socket
       |> assign(:folder_context_menu, nil)
       |> assign(:file_context_menu, %{
         path: normalized_path,
         x: normalize_menu_coordinate(x),
         y: normalize_menu_coordinate(y)
       })
       |> assign(
         :rename_file_form,
         to_form(%{"name" => Path.basename(normalized_path)}, as: :rename_file)
       )
       |> assign(:error_message, nil)}
    else
      {:noreply, assign(socket, :file_context_menu, nil)}
    end
  end

  @impl true
  def handle_event("hide_context_menus", _params, socket) do
    {:noreply,
     socket
     |> assign(:folder_context_menu, nil)
     |> assign(:file_context_menu, nil)}
  end

  @impl true
  def handle_event("create_folder", %{"folder_action" => %{"name" => name}}, socket) do
    create_child_folder(socket, name)
  end

  @impl true
  def handle_event("create_file", %{"file_action" => %{"name" => name}}, socket) do
    create_child_file(socket, name)
  end

  @impl true
  def handle_event("delete_folder", _params, socket) do
    delete_context_folder(socket)
  end

  @impl true
  def handle_event("rename_file", %{"rename_file" => %{"name" => name}}, socket) do
    rename_context_file(socket, name)
  end

  @impl true
  def handle_event("delete_file", _params, socket) do
    delete_context_file(socket)
  end

  @impl true
  def handle_event("search_files", %{"file_search" => %{"pattern" => pattern}}, socket) do
    search_file_pattern(socket, pattern)
  end

  @impl true
  def handle_event("open_file", %{"path" => path}, socket) do
    case load_file_into_socket(socket, path) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, message, socket} ->
        {:noreply, assign(socket, :error_message, message)}
    end
  end

  @impl true
  def handle_event("select_tab", %{"path" => path}, socket) do
    if path in socket.assigns.open_tabs do
      case load_file_into_socket(socket, path) do
        {:ok, socket} ->
          {:noreply, socket}

        {:error, message, socket} ->
          {:noreply, assign(socket, :error_message, message)}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("close_tab", %{"path" => path}, socket) do
    {:noreply, close_file_tab(socket, path)}
  end

  @impl true
  def handle_event("restore_path", %{"folder_path" => folder_path}, socket) do
    path = normalize_path(folder_path, socket.assigns.cwd)

    socket =
      socket
      |> assign(:form, to_form(%{"folder_path" => path}, as: :explorer))
      |> clear_editor()

    case load_entries_result(path, socket.assigns.workspace_root) do
      {:ok, entries} ->
        {:noreply,
         socket
         |> assign(:cwd, path)
         |> assign(:entries, entries)
         |> reset_llm_conversation(path)
         |> assign(:error_message, nil)
         |> maybe_fetch_git_status(path)}

      {:error, message} ->
        {:noreply, assign(socket, :error_message, message)}
    end
  end

  @impl true
  def handle_event("edit_file", %{"editor" => editor}, socket) do
    content = Map.get(editor, "content", "")
    path = Map.get(editor, "path")

    if is_binary(path) and path != socket.assigns.selected_file do
      # A debounced flush for a file the user already switched away from.
      # The old buffer content belongs to the old path; applying it here
      # would corrupt the new selection. Drop it.
      {:noreply, socket}
    else
      EditorState.cache_selected_file(socket, content)
      {:noreply, EditorState.apply_edit(socket, content)}
    end
  end

  @impl true
  def handle_event("save_file", %{"editor" => %{"content" => content}}, socket) do
    save_current_file(socket, content)
  end

  @impl true
  def handle_event("save_file", %{}, socket) do
    save_current_file(socket, socket.assigns.file_content)
  end

  @impl true
  def handle_event("llm_mode", %{"mode" => mode}, socket)
      when mode in ~w(investigate plan implement) do
    if socket.assigns.llm_loading? do
      {:noreply, socket}
    else
      {:noreply, assign(socket, :llm_mode, mode)}
    end
  end

  def handle_event("llm_mode", _, socket), do: {:noreply, socket}

  def handle_event("open_llm", _params, socket) do
    {:noreply,
     socket
     |> LlmImage.refresh()
     |> assign(:llm_modal_open?, true)
     |> assign(:llm_error, nil)}
  end

  @impl true
  def handle_event("close_llm", _params, socket) do
    {:noreply,
     socket
     |> LlmImage.clear()
     |> dismiss_review()
     |> assign(:llm_modal_open?, false)
     |> assign(:llm_mode, "investigate")}
  end

  @impl true
  def handle_event("clear_llm_conversation", _params, socket) do
    {:noreply, delete_active_llm_conversation(socket)}
  end

  @impl true
  def handle_event("delete_llm_conversation", %{"id" => conversation_id}, socket) do
    conversations = Llm.Conversation.list_for_project(socket.assigns.cwd)

    if Enum.any?(conversations, &(&1.id == conversation_id)) do
      Llm.Conversation.delete(conversation_id)

      socket =
        if conversation_id == socket.assigns.llm_conversation_id do
          reset_active_llm_conversation(socket)
        else
          socket
        end
        |> refresh_conversation_selector()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_related_files", _params, socket) do
    {:noreply, update(socket, :related_files_collapsed?, &(!&1))}
  end

  @impl true
  def handle_event("toggle_discovery_related_files", _params, socket) do
    {:noreply, update(socket, :show_discovery_related_files?, &(!&1))}
  end

  @impl true
  def handle_event("toggle_related_context", %{"path" => path}, socket) do
    normalized_path = normalize_path(path, socket.assigns.cwd)

    if normalized_path in socket.assigns.related_files do
      included? = related_file_included?(socket, normalized_path)

      {:noreply,
       update(socket, :related_file_context_overrides, fn overrides ->
         Map.put(overrides, normalized_path, not included?)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("review_action", %{"id" => id, "decision" => decision}, socket) do
    case socket.assigns.review_action do
      %{id: ^id, worker: pid, ref: ref, kind: kind, running: running} = action
      when ref == socket.assigns.llm_run_ref ->
        cond do
          decision == "allow" and not running and kind == :edit and socket.assigns.dirty? ->
            send(pid, {:review_decision, id, :deny})

            {:noreply,
             assign(socket,
               review_action: nil,
               action_note: "Save your open changes before editing."
             )}

          decision == "allow" and not running ->
            send(pid, {:review_decision, id, :allow})
            pending = if kind == :command, do: %{action | running: true}
            {:noreply, assign(socket, review_action: pending)}

          decision == "deny" ->
            send(pid, {:review_decision, id, :deny})
            note = if running, do: "Cancellation requested.", else: "Action declined."
            {:noreply, assign(socket, review_action: nil, action_note: note)}

          true ->
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("undo_agent_edit", %{"id" => id}, socket) do
    case socket.assigns.agent_undo do
      [%{id: ^id} = undo | rest]
      when not socket.assigns.llm_loading? and not socket.assigns.dirty? ->
        if undo.root == (Editor.ProjectRoot.find(socket.assigns.cwd) || socket.assigns.cwd) do
          case Llm.WorkspaceActions.rollback(undo) do
            :ok ->
              {:noreply,
               socket
               |> assign(agent_undo: rest, action_note: "Undid edit to #{undo.path}")
               |> refresh_agent_file(undo, undo.original)}

            {:error, reason} ->
              {:noreply,
               assign(socket, :action_note, "Undo refused (#{reason}). Disk content preserved.")}
          end
        else
          {:noreply,
           assign(socket, :action_note, "Return to the original workspace before undoing.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("validate_llm", _params, socket), do: {:noreply, socket}

  def handle_event("remove_llm_image", _params, socket) do
    {:noreply, LlmImage.clear(socket)}
  end

  def handle_event("ask_llm", %{"llm" => %{"question" => question}}, socket) do
    provider = socket.assigns.llm_provider
    mode = socket.assigns.llm_mode
    request_assigns = Map.put(llm_request_assigns(socket.assigns), :llm_mode, mode)
    owner = self()
    ref = make_ref()
    question = String.trim(question || "")

    question =
      if question == "" and socket.assigns.uploads.llm_image.entries != [],
        do: "Describe this image.",
        else: question

    with {:ok, prepared} <- EditorLlm.prepare_request(request_assigns, question),
         {:ok, image} <- LlmImage.consume(socket) do
      {:noreply,
       socket
       |> EditorLlm.apply_updates(prepared.socket_updates)
       |> assign(:llm_run_ref, ref)
       |> assign(review_action: nil, project_result: nil, action_note: nil)
       |> assign(:llm_stats, %{mode: mode})
       |> assign(:llm_mode, if(mode == "implement", do: "investigate", else: mode))
       |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))
       |> push_event("editor:clear_llm_input", %{})
       |> start_async(:ask_llm, fn ->
         Llm.with_backend(provider, fn ->
           Llm.VeniceRun.watch(owner, ref, fn ->
             run = fn -> EditorLlm.tool_agent_chat(request_assigns, question, image) end

             if mode == "implement" do
               root = Editor.ProjectRoot.find(request_assigns.cwd) || request_assigns.cwd
               Llm.WorkspaceActions.review(owner, ref, root, run)
             else
               run.()
             end
           end)
         end)
       end)}
    else
      {:noop, :loading} -> {:noreply, socket}
      {:error, message} when is_binary(message) -> {:noreply, assign(socket, :llm_error, message)}
      {:error, updates} -> {:noreply, EditorLlm.apply_updates(socket, updates)}
    end
  end

  # -- settings menu ----------------------------------------------------------

  def handle_event("toggle_settings", _params, socket) do
    if socket.assigns.settings_open?,
      do: {:noreply, assign(socket, :settings_open?, false)},
      else: {:noreply, SettingsMenu.open(socket, socket.assigns.cwd)}
  end

  def handle_event("close_settings", _params, socket) do
    {:noreply, assign(socket, :settings_open?, false)}
  end

  def handle_event("select_provider", %{"provider" => key}, socket) do
    if socket.assigns.llm_loading? or socket.assigns.llama_restarting? do
      {:noreply, put_flash(socket, :error, "Wait for the current operation to finish.")}
    else
      case Llm.select_provider(key) do
        {:ok, provider} when provider == socket.assigns.llm_provider ->
          {:noreply, socket}

        {:ok, provider} ->
          {:noreply,
           socket
           |> assign(:llm_provider, provider)
           |> reset_active_llm_conversation()
           |> SettingsMenu.refresh_status()
           |> put_flash(:info, "Provider changed for this session. Started a fresh chat.")}

        {:error, reason} ->
          message =
            case reason do
              :missing_venice_api_key -> "Enter a Venice API key in Settings."
              :missing_venice_model -> "Select a Venice model profile in Settings."
              _ -> "The selected provider is unavailable."
            end

          {:noreply, put_flash(socket, :error, message)}
      end
    end
  end

  def handle_event("save_settings", _, %{assigns: %{llm_provider: :venice}} = socket),
    do: {:noreply, socket}

  def handle_event("save_settings", %{"settings" => params}, socket) do
    case Llm.Settings.update(params) do
      {:ok, settings, %{restart_required?: true}} ->
        if SettingsMenu.venice_profile?(settings.profile) do
          {:noreply,
           socket
           |> LlmImage.clear()
           |> LlmImage.refresh()
           |> SettingsMenu.assign_form(settings)
           |> assign(:llm_provider, :venice)
           |> SettingsMenu.refresh_status()
           |> SettingsMenu.restart()
           |> put_flash(:info, "Settings saved. Switched to Venice · #{settings.profile}.")
           |> start_async(:stop_llama_server, fn -> Llm.LlamaServer.stop_process() end)}
        else
          {:noreply,
           socket
           |> LlmImage.clear()
           |> LlmImage.refresh()
           |> SettingsMenu.assign_form(settings)
           |> assign(:llm_provider, :http)
           |> put_flash(
             :info,
             "Settings saved. Restarting llama-server with #{settings.profile}."
           )
           |> SettingsMenu.restart()}
        end

      {:ok, settings, _info} ->
        {:noreply,
         socket
         |> SettingsMenu.assign_form(settings)
         |> put_flash(:info, "Settings saved.")}

      {:error, errors} when is_map(errors) ->
        {:noreply, SettingsMenu.assign_errors(socket, params, errors)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not save settings: #{inspect(reason)}")}
    end
  end

  def handle_event("restart_llama_server", _params, socket) do
    {:noreply, SettingsMenu.restart(socket)}
  end

  def handle_event("refresh_llm_status", _params, socket) do
    {:noreply, SettingsMenu.refresh_status(socket)}
  end

  def handle_event("index_project", _params, socket) do
    {:noreply, SettingsMenu.start_index(socket, socket.assigns.cwd)}
  end

  def handle_event("refresh_project_index", _params, socket) do
    {:noreply, SettingsMenu.refresh_index(socket, socket.assigns.cwd)}
  end

  # -- projects ---------------------------------------------------------------

  def handle_event("add_project", %{"project" => params}, socket) do
    case WorkspaceProjects.prepare_create(params) do
      {:ok, project_attrs} ->
        case Workspaces.create_project(project_attrs) do
          {:ok, project} ->
            {:noreply, WorkspaceProjects.handle_create_success(socket, project)}

          {:error, changeset} ->
            {:noreply, WorkspaceProjects.handle_create_failure(socket, changeset)}
        end

      {:error, socket_updates} ->
        {:noreply,
         WorkspaceProjects.assign_defaults(socket)
         |> then(fn s ->
           Enum.reduce(socket_updates, s, fn {k, v}, acc -> assign(acc, k, v) end)
         end)}
    end
  end

  def handle_event("sync_project", %{"id" => project_id}, socket) do
    case Workspaces.get_project(project_id) do
      nil ->
        {:noreply, assign(socket, :project_error, "Project not found.")}

      project ->
        socket = WorkspaceProjects.mark_syncing(socket, project.id)

        {:noreply,
         socket
         |> assign(:project_error, nil)
         |> start_async({:sync_project, project.id}, fn ->
           Editor.Workspaces.Sync.run(project)
         end)}
    end
  end

  def handle_event("delete_project", %{"id" => project_id}, socket) do
    case Workspaces.delete_project(project_id) do
      {:ok, _project} ->
        {:noreply, WorkspaceProjects.refresh_projects(socket)}

      {:error, :not_found} ->
        {:noreply, assign(socket, :project_error, "Project not found.")}

      {:error, reason} ->
        {:noreply, assign(socket, :project_error, "Could not delete: #{inspect(reason)}")}
    end
  end

  def handle_event("select_project", %{"id" => project_id}, socket) do
    case Workspaces.resolve(project_id) do
      {:ok, workspace} ->
        socket =
          socket
          |> assign(:cwd, workspace.root)
          |> assign(:workspace_root, workspace.root)
          |> assign(:entries, Workspace.load_entries(workspace.root, workspace.root))
          |> clear_editor()
          |> reset_llm_conversation(workspace.root)
          |> maybe_fetch_git_status(workspace.root)

        {:noreply, socket}

      {:error, :not_found} ->
        {:noreply, assign(socket, :project_error, "Project not found.")}
    end
  end

  def handle_async(:stop_llama_server, _result, socket) do
    {:noreply, SettingsMenu.refresh_status(socket)}
  end

  @impl true
  def handle_async(:ask_llm, {:ok, {:error, reason}}, socket) do
    {:noreply, EditorLlm.handle_failure(socket, :request_failed, reason)}
  end

  # The request task raised or exited. Without this clause the crash reached
  # the LiveView as a FunctionClauseError and took the page down; now the
  # modal shows the failure and the task's own crash report stays in the log.
  def handle_async(:ask_llm, {:exit, reason}, socket) do
    Logger.error("LLM request task crashed: #{inspect(reason, limit: 20)}")
    {:noreply, EditorLlm.handle_failure(dismiss_review(socket), :task_crashed, reason)}
  end

  @impl true
  def handle_async(
        :ask_llm,
        {:ok, {:ok, %{response: response, llm_context: llm_context}}},
        socket
      ) do
    {:noreply,
     EditorLlm.handle_success(socket, response, llm_context)
     |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))}
  end

  @impl true
  def handle_async({:git_status, cwd}, {:ok, {:ok, status}}, socket) do
    if socket.assigns.cwd == cwd do
      {:noreply, assign(socket, :cwd_git_status, status)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:git_status, _cwd}, {:ok, {:error, _reason}}, socket) do
    {:noreply, assign(socket, :cwd_git_status, nil)}
  end

  @impl true
  def handle_async({:git_status, _cwd}, {:exit, _reason}, socket) do
    {:noreply, assign(socket, :cwd_git_status, nil)}
  end

  def handle_async(:restart_llama_server, {:ok, :ok}, socket) do
    {:noreply,
     socket
     |> assign(:llama_restarting?, false)
     |> SettingsMenu.refresh_status()}
  end

  def handle_async(:restart_llama_server, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:llama_restarting?, false)
     |> SettingsMenu.refresh_status()
     |> put_flash(:error, "llama-server restart failed: #{SettingsMenu.error_message(reason)}")}
  end

  def handle_async(:restart_llama_server, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:llama_restarting?, false)
     |> SettingsMenu.refresh_status()
     |> put_flash(:error, "llama-server restart crashed: #{inspect(reason)}")}
  end

  def handle_async(:llm_status_check, {:ok, status}, socket) do
    {:noreply, SettingsMenu.status_checked(socket, status)}
  end

  def handle_async(:llm_status_check, {:exit, _reason}, socket) do
    {:noreply, SettingsMenu.status_checked(socket, %{error: :status_unavailable})}
  end

  def handle_async({:sync_project, project_id}, {:ok, {:ok, _project, _info}}, socket) do
    {:noreply,
     socket
     |> WorkspaceProjects.clear_syncing(project_id)
     |> WorkspaceProjects.refresh_projects()
     |> assign(:project_success, "Sync complete.")}
  end

  def handle_async({:sync_project, project_id}, {:ok, {:error, _project, reason}}, socket) do
    {:noreply,
     socket
     |> WorkspaceProjects.clear_syncing(project_id)
     |> WorkspaceProjects.refresh_projects()
     |> assign(:project_error, "Sync failed: #{inspect(reason)}")}
  end

  def handle_async({:sync_project, project_id}, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> WorkspaceProjects.clear_syncing(project_id)
     |> assign(:project_error, "Sync crashed: #{inspect(reason)}")}
  end

  # Must precede the clause below: Editor.Formatter.format/1 returns
  # {:ok, :skipped} for an extension it does not format, which the general
  # {:ok, {:ok, formatted}} pattern also matches. Sitting after it, this
  # clause never ran, so saving an unformattable file that was still
  # selected and unedited assigned the atom :skipped as the buffer's
  # content and flashed "Saved and formatted."
  def handle_async({:format_file, _path}, {:ok, {:ok, :skipped}}, socket), do: {:noreply, socket}

  def handle_async({:format_file, path}, {:ok, {:ok, formatted}}, socket)
      when is_binary(formatted) do
    # Only adopt the formatted text if this file is still open and the user
    # has not typed since the save. Otherwise disk is already formatted and
    # the next save picks it up.
    if socket.assigns.selected_file == path and not socket.assigns.dirty? do
      EditorState.cache_file(path, formatted)
      {:noreply, EditorState.apply_save(socket, formatted, "Saved and formatted.", nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:format_file, _path}, {:ok, {:error, message}}, socket) do
    Logger.warning("Post-save formatting failed: #{message}")
    {:noreply, put_flash(socket, :error, "Saved, but formatting failed: #{message}")}
  end

  def handle_async({:format_file, _path}, {:exit, reason}, socket) do
    Logger.error("Format task crashed: #{inspect(reason, limit: 20)}")
    {:noreply, put_flash(socket, :error, "Saved, but formatting crashed.")}
  end

  @impl true
  def handle_info({:review_request, ref, pid, id, kind, root, details}, socket) do
    if socket.assigns.llm_run_ref == ref and socket.assigns.llm_loading? and
         socket.assigns.llm_modal_open? and is_nil(socket.assigns.review_action) do
      action = %{
        id: id,
        worker: pid,
        ref: ref,
        kind: kind,
        root: root,
        details: details,
        running: false
      }

      {:noreply, assign(socket, :review_action, action)}
    else
      send(pid, {:review_decision, id, :deny})
      {:noreply, socket}
    end
  end

  def handle_info({:review_done, ref}, socket) do
    if socket.assigns.llm_run_ref == ref,
      do: {:noreply, assign(socket, :review_action, nil)},
      else: {:noreply, socket}
  end

  def handle_info({:task_result, ref, result}, socket) do
    if socket.assigns.llm_run_ref == ref do
      {:noreply, assign(socket, project_result: result, action_note: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:edit_applied, ref, undo}, socket) do
    if socket.assigns.llm_run_ref == ref do
      item = Map.put(undo, :id, Integer.to_string(System.unique_integer([:positive])))

      {:noreply,
       socket
       |> assign(
         agent_undo: Enum.take([item | socket.assigns.agent_undo], 6),
         action_note: "Applied #{undo.path}. Validation pending.",
         project_result: nil
       )
       |> refresh_agent_file(undo, undo.current.body)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:llm_progress, ref, stats}, socket) do
    if ref == socket.assigns.llm_run_ref do
      {:noreply, update(socket, :llm_stats, &Map.merge(&1, stats))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:open_files_updated, cached_open_files}, socket) do
    {:noreply, assign(socket, :cached_open_files, cached_open_files)}
  end

  def handle_info(:check_llm_status, socket) do
    {:noreply, SettingsMenu.check_status(socket)}
  end

  def handle_info({:project_index_progress, progress}, socket) do
    {:noreply, SettingsMenu.index_progress(socket, progress, socket.assigns.cwd)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <main
        id="editor-shell"
        class="flex h-screen w-full"
        phx-hook="EditorShell"
        data-selected-file-path={@selected_file || ""}
        data-llm-modal-open={to_string(@llm_modal_open?)}
      >
        <aside
          id="editor-sidebar"
          class="flex h-screen w-[15%] shrink-0 flex-col border-r border-base-300 bg-base-200"
        >
          <div class="border-b border-base-300 p-2">
            <div
              id="sidebar-mode-toggle"
              class="mb-2 grid grid-cols-3 gap-1 rounded-md bg-base-300/50 p-1 text-xs"
            >
              <button
                id="show-files-sidebar-button"
                type="button"
                phx-click="show_sidebar_mode"
                phx-value-mode="files"
                aria-pressed={to_string(@sidebar_mode == :files)}
                class={[
                  "rounded px-2 py-1 font-medium transition",
                  @sidebar_mode == :files && "bg-base-100 text-base-content shadow-sm",
                  @sidebar_mode != :files && "text-base-content/60 hover:bg-base-200"
                ]}
              >
                Files
              </button>

              <button
                id="show-projects-sidebar-button"
                type="button"
                phx-click="show_sidebar_mode"
                phx-value-mode="projects"
                aria-pressed={to_string(@sidebar_mode == :projects)}
                class={[
                  "rounded px-2 py-1 font-medium transition",
                  @sidebar_mode == :projects && "bg-base-100 text-base-content shadow-sm",
                  @sidebar_mode != :projects && "text-base-content/60 hover:bg-base-200"
                ]}
              >
                Projects
              </button>

              <button
                id="show-conversations-sidebar-button"
                type="button"
                phx-click="show_sidebar_mode"
                phx-value-mode="conversations"
                aria-pressed={to_string(@sidebar_mode == :conversations)}
                class={[
                  "rounded px-2 py-1 font-medium transition",
                  @sidebar_mode == :conversations && "bg-base-100 text-base-content shadow-sm",
                  @sidebar_mode != :conversations && "text-base-content/60 hover:bg-base-200"
                ]}
              >
                Chats
              </button>
            </div>

            <.form
              :if={@sidebar_mode == :files}
              for={@form}
              id="folder-search-form"
              phx-submit="open_path"
              phx-hook="FolderPathStorage"
              data-storage-key="editor:last_folder_path"
              class="w-full"
            >
              <.input
                field={@form[:folder_path]}
                id="folder-path"
                type="text"
                placeholder="/home/ubuntu/project"
                class="w-full rounded-md border border-base-300 bg-base-100 px-3 py-2 text-sm outline-none transition focus:border-primary"
              />
            </.form>
          </div>

          <div
            :if={@sidebar_mode == :files}
            id="file-explorer"
            class="flex-1 overflow-y-auto p-2"
            phx-hook="FileExplorerContextMenu"
          >
            <div
              class="mb-2 truncate rounded-md px-2 py-1 text-xs uppercase tracking-wide text-base-content/50"
              data-context-folder-path={@cwd}
            >
              {@cwd}
            </div>

            <%= if @error_message do %>
              <div
                id="explorer-error"
                class="mb-2 rounded-md border border-error/30 bg-error/10 px-2 py-2 text-xs text-error"
              >
                {@error_message}
              </div>
            <% end %>

            <div class="space-y-1">
              <%= for entry <- @entries do %>
                <.tree_node entry={entry} depth={0} selected_file={@selected_file} />
              <% end %>
            </div>
          </div>

          <div
            :if={@sidebar_mode == :projects}
            id="project-manager"
            class="flex-1 overflow-y-auto p-2"
          >
            <div class="mb-2 rounded-md px-2 py-1 text-xs uppercase tracking-wide text-base-content/50">
              Projects
            </div>

            <%= if @project_error do %>
              <div
                id="project-error"
                class="mb-2 rounded-md border border-error/30 bg-error/10 px-2 py-2 text-xs text-error"
              >
                {@project_error}
              </div>
            <% end %>

            <%= if @project_success do %>
              <div
                id="project-success"
                class="mb-2 rounded-md border border-success/30 bg-success/10 px-2 py-2 text-xs text-success"
              >
                {@project_success}
              </div>
            <% end %>

            <.form
              for={@project_form}
              id="add-project-form"
              phx-submit="add_project"
              class="mb-4 space-y-2"
            >
              <.input
                field={@project_form[:name]}
                id="project-name"
                type="text"
                placeholder="Project name"
                class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
              />
              <.input
                field={@project_form[:git_url]}
                id="project-git-url"
                type="text"
                placeholder="git@github.com:org/repo.git"
                class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
              />
              <.input
                field={@project_form[:branch]}
                id="project-branch"
                type="text"
                placeholder="main"
                class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
              />
              <button
                id="add-project-button"
                type="submit"
                class="w-full rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300"
              >
                Add Project
              </button>
            </.form>

            <div
              :if={@projects == []}
              id="projects-empty"
              class="rounded-md border border-base-300 bg-base-100 px-3 py-3 text-xs text-base-content/60"
            >
              No projects yet. Add one above to clone it.
            </div>

            <div class="space-y-2">
              <div
                :for={project <- @projects}
                id={"project-card-#{project.id}"}
                class="rounded-md border border-base-300 bg-base-100 p-2"
              >
                <div class="flex items-start justify-between gap-2">
                  <button
                    id={"select-project-#{project.id}"}
                    type="button"
                    phx-click="select_project"
                    phx-value-id={project.id}
                    class="min-w-0 flex-1 text-left"
                  >
                    <div class="truncate text-sm font-medium">{project.name}</div>
                    <div class="mt-1 truncate text-[0.7rem] text-base-content/50">
                      {project.git_url}
                    </div>
                    <div class="mt-1 text-[0.7rem] text-base-content/50">
                      {WorkspaceProjects.sync_status_label(project)}
                    </div>
                  </button>
                </div>

                <div class="mt-2 flex gap-2">
                  <button
                    id={"sync-project-#{project.id}"}
                    type="button"
                    phx-click="sync_project"
                    phx-value-id={project.id}
                    disabled={WorkspaceProjects.syncing?(assigns, project.id)}
                    class="flex-1 rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300 disabled:cursor-not-allowed disabled:opacity-50"
                  >
                    {if WorkspaceProjects.syncing?(assigns, project.id),
                      do: "Syncing...",
                      else: "Sync"}
                  </button>

                  <button
                    id={"delete-project-#{project.id}"}
                    type="button"
                    phx-click="delete_project"
                    phx-value-id={project.id}
                    aria-label={"Delete #{project.name}"}
                    class="rounded-md border border-error/40 bg-error/10 px-2 py-1.5 text-xs font-medium text-error transition hover:bg-error/20"
                  >
                    <.icon name="hero-x-mark" class="h-4 w-4" />
                  </button>
                </div>
              </div>
            </div>
          </div>

          <div
            :if={@sidebar_mode == :conversations}
            id="conversation-selector"
            data-version={@conversation_list_version}
            class="flex-1 overflow-y-auto p-2"
          >
            <div class="mb-2 rounded-md px-2 py-1 text-xs uppercase tracking-wide text-base-content/50">
              Conversations
            </div>

            <div
              :if={conversation_list(@cwd, @conversation_list_version) == []}
              id="conversation-selector-empty"
              class="rounded-md border border-base-300 bg-base-100 px-3 py-3 text-xs text-base-content/60"
            >
              No saved conversations for this folder yet.
            </div>

            <div class="space-y-1">
              <div
                :for={conversation <- conversation_list(@cwd, @conversation_list_version)}
                id={"conversation-card-#{conversation_dom_id(conversation.id)}"}
                class={[
                  "flex items-start gap-1 rounded-md transition hover:bg-base-300",
                  @llm_conversation_id == conversation.id && "bg-base-300 font-medium"
                ]}
              >
                <button
                  id={"select-conversation-#{conversation_dom_id(conversation.id)}"}
                  type="button"
                  phx-click="select_llm_conversation"
                  phx-value-id={conversation.id}
                  class="min-w-0 flex-1 px-2 py-2 text-left text-xs"
                >
                  <div class="truncate text-base-content">
                    {conversation_title(conversation)}
                  </div>
                  <div class="mt-1 truncate text-[0.7rem] text-base-content/50">
                    {conversation_subtitle(conversation)}
                  </div>
                </button>

                <button
                  id={"delete-conversation-#{conversation_dom_id(conversation.id)}"}
                  type="button"
                  phx-click="delete_llm_conversation"
                  phx-value-id={conversation.id}
                  aria-label={"Delete #{conversation_title(conversation)}"}
                  class="mt-1 mr-1 rounded p-1 text-base-content/40 transition hover:bg-base-100 hover:text-error"
                >
                  <.icon name="hero-x-mark" class="h-4 w-4" />
                </button>
              </div>
            </div>
          </div>

          <SettingsMenu.settings_menu
            open?={@settings_open?}
            form={@settings_form}
            provider={@llm_provider}
            busy={@llm_loading?}
            status={@llm_status}
            restarting?={@llama_restarting?}
            cwd={@cwd}
            index={@project_index}
            index_progress={@project_index_progress}
          />
        </aside>

        <%= if @folder_context_menu do %>
          <div
            id="folder-context-menu"
            class="fixed z-50 w-72 overflow-hidden rounded-md border border-base-300 bg-base-100 text-sm shadow-xl"
            style={"left: #{@folder_context_menu.x}px; top: #{@folder_context_menu.y}px;"}
          >
            <div class="border-b border-base-300 bg-base-200 px-3 py-2">
              <div class="truncate text-xs font-semibold uppercase tracking-wide text-base-content/60">
                Folder
              </div>
              <div class="mt-1 truncate font-medium" title={@folder_context_menu.path}>
                {Path.basename(@folder_context_menu.path)}
              </div>
            </div>

            <div class="space-y-3 p-3">
              <.form
                for={@new_folder_form}
                id="context-new-folder-form"
                phx-submit="create_folder"
                class="space-y-2"
              >
                <.input
                  field={@new_folder_form[:name]}
                  id="context-new-folder-name"
                  type="text"
                  placeholder="New folder"
                  class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
                />
                <button
                  id="context-create-folder-button"
                  type="submit"
                  class="w-full rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300"
                >
                  Create Folder
                </button>
              </.form>

              <.form
                for={@new_file_form}
                id="context-new-file-form"
                phx-submit="create_file"
                class="space-y-2"
              >
                <.input
                  field={@new_file_form[:name]}
                  id="context-new-file-name"
                  type="text"
                  placeholder="New file"
                  class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
                />
                <button
                  id="context-create-file-button"
                  type="submit"
                  class="w-full rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300"
                >
                  Create File
                </button>
              </.form>
            </div>

            <div class="border-t border-base-300 p-3">
              <button
                id="context-delete-folder-button"
                type="button"
                phx-click="delete_folder"
                class="w-full rounded-md border border-error/40 bg-error/10 px-2 py-1.5 text-xs font-medium text-error transition hover:bg-error/20"
              >
                Delete Empty Folder
              </button>
            </div>
          </div>
        <% end %>

        <%= if @file_context_menu do %>
          <div
            id="file-context-menu"
            class="fixed z-50 w-72 overflow-hidden rounded-md border border-base-300 bg-base-100 text-sm shadow-xl"
            style={"left: #{@file_context_menu.x}px; top: #{@file_context_menu.y}px;"}
          >
            <div class="border-b border-base-300 bg-base-200 px-3 py-2">
              <div class="truncate text-xs font-semibold uppercase tracking-wide text-base-content/60">
                File
              </div>
              <div class="mt-1 truncate font-medium" title={@file_context_menu.path}>
                {Path.basename(@file_context_menu.path)}
              </div>
            </div>

            <div class="space-y-3 p-3">
              <.form
                for={@rename_file_form}
                id="context-rename-file-form"
                phx-submit="rename_file"
                class="space-y-2"
              >
                <.input
                  field={@rename_file_form[:name]}
                  id="context-rename-file-name"
                  type="text"
                  placeholder="Filename"
                  class="w-full rounded-md border border-base-300 bg-base-100 px-2 py-1.5 text-xs outline-none transition focus:border-primary"
                />
                <button
                  id="context-rename-file-button"
                  type="submit"
                  class="w-full rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300"
                >
                  Rename File
                </button>
              </.form>

              <button
                id="context-copy-file-path-button"
                type="button"
                data-clipboard-text={@file_context_menu.path}
                class="w-full rounded-md border border-base-300 bg-base-200 px-2 py-1.5 text-xs font-medium transition hover:bg-base-300"
              >
                Copy Path
              </button>
            </div>

            <div class="border-t border-base-300 p-3">
              <button
                id="context-delete-file-button"
                type="button"
                phx-click="delete_file"
                class="w-full rounded-md border border-error/40 bg-error/10 px-2 py-1.5 text-xs font-medium text-error transition hover:bg-error/20"
              >
                Delete File
              </button>
            </div>
          </div>
        <% end %>

        <section id="editor-main" class="flex h-screen min-w-0 flex-1 flex-col bg-base-100">
          <header class="border-b border-base-300">
            <div class="flex items-center justify-between px-4 py-3">
              <div class="min-w-0">
                <div class="truncate text-sm font-medium">
                  {selected_file_label(@selected_file)}
                </div>
                <div class="mt-1 flex items-center gap-2 text-xs text-base-content/60">
                  <%= if @selected_file do %>
                    <span>{if @dirty?, do: "Unsaved changes", else: "Saved"}</span>
                  <% else %>
                    <span>
                      Ask the LLM about the current folder or open a file for file-specific context.
                    </span>
                  <% end %>

                  <%= if @cwd_git_status do %>
                    <span class="rounded bg-base-300 px-1.5 py-0.5 font-mono text-[0.65rem]">
                      {@cwd_git_status.branch}
                    </span>
                    <%= if @cwd_git_status.dirty? do %>
                      <span class="text-warning">
                        {length(@cwd_git_status.dirty_files)} modified
                      </span>
                    <% else %>
                      <span class="text-success">clean</span>
                    <% end %>
                  <% end %>
                </div>
              </div>

              <div class="flex items-center gap-2">
                <button
                  id="open-llm-button"
                  type="button"
                  phx-click="open_llm"
                  data-llm-state={SettingsMenu.ask_llm_state(@llm_status, @llama_restarting?)}
                  title={SettingsMenu.ask_llm_title(@llm_status, @llama_restarting?)}
                  class={[
                    "rounded-md border border-base-300 bg-base-200 px-3 py-2 text-sm font-medium transition hover:bg-base-300",
                    SettingsMenu.ask_llm_class(
                      SettingsMenu.ask_llm_state(@llm_status, @llama_restarting?)
                    )
                  ]}
                >
                  Ask LLM
                </button>

                <%= if @selected_file do %>
                  <.form for={@editor_form} id="editor-save-form" phx-submit="save_file">
                    <button
                      id="save-file-button"
                      type="submit"
                      class="rounded-md border border-base-300 bg-base-200 px-3 py-2 text-sm font-medium transition hover:bg-base-300 disabled:cursor-not-allowed disabled:opacity-50"
                      disabled={!@dirty?}
                    >
                      Save
                    </button>
                  </.form>
                <% end %>
              </div>
            </div>

            <nav
              id="open-file-tabs"
              class="flex h-10 min-w-0 overflow-hidden border-t border-base-300 bg-base-200/60"
              aria-label="Open files"
            >
              <div
                :if={@open_tabs == []}
                id="open-file-tabs-empty"
                class="flex min-w-0 flex-1 items-center gap-3 px-4"
              >
                <span class="shrink-0 text-xs text-base-content/50">No open files</span>
                <.form
                  for={@file_search_form}
                  id="file-pattern-search-form"
                  phx-submit="search_files"
                  class="flex min-w-0 flex-1 items-center gap-2"
                >
                  <.input
                    field={@file_search_form[:pattern]}
                    id="file-pattern-search"
                    type="text"
                    placeholder="Search pattern in files"
                    class="h-7 min-w-0 flex-1 rounded-md border border-base-300 bg-base-100 px-2 py-1 text-xs outline-none transition focus:border-primary"
                  />
                  <button
                    id="file-pattern-search-button"
                    type="submit"
                    class="h-7 shrink-0 rounded-md border border-base-300 bg-base-100 px-2 text-xs font-medium transition hover:bg-base-300"
                  >
                    Search
                  </button>
                </.form>
              </div>

              <div
                :for={path <- @open_tabs}
                id={"open-tab-#{file_tab_dom_id(path)}"}
                class={[
                  "flex min-w-0 flex-1 basis-0 items-center border-r border-base-300",
                  @selected_file == path && "bg-base-100"
                ]}
              >
                <button
                  id={"select-tab-#{file_tab_dom_id(path)}"}
                  type="button"
                  phx-click="select_tab"
                  phx-value-path={path}
                  title={path}
                  class={[
                    "min-w-0 flex-1 truncate px-3 py-2 text-left text-xs transition hover:bg-base-300/70",
                    @selected_file == path && "font-medium"
                  ]}
                >
                  {open_tab_label(path)}
                  <span :if={@selected_file == path and @dirty?} class="text-warning">*</span>
                </button>

                <button
                  id={"close-tab-#{file_tab_dom_id(path)}"}
                  type="button"
                  phx-click="close_tab"
                  phx-value-path={path}
                  aria-label={"Close #{open_tab_label(path)}"}
                  class="flex h-full w-8 shrink-0 items-center justify-center text-base-content/50 transition hover:bg-base-300 hover:text-base-content"
                >
                  <.icon name="hero-x-mark" class="h-4 w-4" />
                </button>
              </div>
            </nav>

            <div
              :if={@related_files != []}
              id="related-file-links"
              class="flex min-w-0 items-center gap-2 border-t border-base-300 bg-base-100 px-4 py-2"
            >
              <button
                id="toggle-related-files-button"
                type="button"
                phx-click="toggle_related_files"
                aria-expanded={to_string(not @related_files_collapsed?)}
                class="flex shrink-0 items-center gap-1 rounded-md px-1.5 py-1 text-xs font-medium uppercase tracking-wide text-base-content/60 transition hover:bg-base-200 hover:text-base-content"
              >
                <.icon
                  name={
                    if(@related_files_collapsed?,
                      do: "hero-chevron-right",
                      else: "hero-chevron-down"
                    )
                  }
                  class="h-3.5 w-3.5"
                />
                <span>Related</span>
                <span class="rounded bg-base-300 px-1.5 py-0.5 text-[0.65rem] leading-none">
                  {length(@related_files)}
                </span>
              </button>

              <button
                :if={!@related_files_collapsed?}
                id="toggle-discovery-related-files-button"
                type="button"
                phx-click="toggle_discovery_related_files"
                aria-pressed={to_string(@show_discovery_related_files?)}
                class={[
                  "flex shrink-0 items-center gap-1 rounded-md px-1.5 py-1 text-xs font-medium transition hover:bg-base-200 hover:text-base-content",
                  @show_discovery_related_files? && "text-base-content/80",
                  !@show_discovery_related_files? && "text-base-content/45"
                ]}
              >
                <.icon
                  name={if(@show_discovery_related_files?, do: "hero-eye", else: "hero-eye-slash")}
                  class="h-3.5 w-3.5"
                />
                <span>Related</span>
              </button>

              <div
                :if={!@related_files_collapsed?}
                id="related-file-link-list"
                class="flex min-w-0 flex-1 flex-wrap items-center gap-2"
              >
                <div
                  :for={
                    path <-
                      displayed_related_files(
                        @selected_file,
                        @related_files,
                        @show_discovery_related_files?
                      )
                  }
                  id={"related-file-#{file_tab_dom_id(path)}"}
                  class="group relative shrink-0"
                >
                  <div class="flex max-w-80 items-center rounded-md border border-base-300 bg-base-200 text-xs transition hover:bg-base-300">
                    <button
                      type="button"
                      phx-click="open_file"
                      phx-value-path={path}
                      class="flex min-w-0 items-center gap-1 px-2 py-1 text-left"
                    >
                      <span class="truncate">{related_file_label(@cwd, path)}</span>
                      <span
                        id={"related-file-reason-#{file_tab_dom_id(path)}"}
                        class="shrink-0 rounded bg-base-300 px-1 py-0.5 text-[0.65rem] leading-none text-base-content/60"
                      >
                        {related_file_reason(@selected_file, path)}
                      </span>
                    </button>

                    <button
                      id={"toggle-related-context-#{file_tab_dom_id(path)}"}
                      type="button"
                      phx-click="toggle_related_context"
                      phx-value-path={path}
                      aria-pressed={
                        to_string(
                          related_file_included?(
                            @selected_file,
                            path,
                            @related_file_context_overrides
                          )
                        )
                      }
                      class={[
                        "border-l border-base-300 px-1.5 py-1 font-medium transition",
                        related_file_included?(
                          @selected_file,
                          path,
                          @related_file_context_overrides
                        ) && "text-success",
                        !related_file_included?(
                          @selected_file,
                          path,
                          @related_file_context_overrides
                        ) && "text-base-content/40"
                      ]}
                    >
                      <.icon
                        name={
                          if(
                            related_file_included?(
                              @selected_file,
                              path,
                              @related_file_context_overrides
                            ),
                            do: "hero-check",
                            else: "hero-minus"
                          )
                        }
                        class="h-3.5 w-3.5"
                      />
                    </button>
                  </div>

                  <div class="pointer-events-none absolute left-0 top-full z-40 mt-2 hidden w-72 rounded-md border border-base-300 bg-neutral px-3 py-2 text-xs text-neutral-content shadow-xl group-hover:block">
                    <div class="truncate font-medium">{Path.relative_to(path, @cwd)}</div>
                    <div class="mt-1 text-neutral-content/70">
                      Relationship: {related_file_reason(@selected_file, path)}
                    </div>
                    <div class="mt-1 text-neutral-content/70">
                      LLM context: {if related_file_included?(
                                         @selected_file,
                                         path,
                                         @related_file_context_overrides
                                       ),
                                       do: "included",
                                       else: "excluded"}
                    </div>
                    <div
                      :if={!strong_related_file?(@selected_file, path)}
                      class="mt-1 text-neutral-content/60"
                    >
                      Shown for discovery only; not included in default LLM context.
                    </div>
                    <div class="mt-2 text-neutral-content/70">Functions</div>
                    <div
                      id={"related-file-functions-#{file_tab_dom_id(path)}"}
                      class="mt-1 flex flex-wrap gap-1"
                    >
                      <%= for function <- related_file_functions(@selected_file, path) do %>
                        <span
                          class="max-w-full truncate rounded bg-neutral-content/10 px-1.5 py-0.5 font-mono"
                          title={"#{function.head} (lines #{function.start_line}-#{function.end_line})"}
                        >
                          {function.name}
                        </span>
                      <% end %>
                      <span
                        :if={related_file_functions(@selected_file, path) == []}
                        class="text-neutral-content/60"
                      >
                        None found
                      </span>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </header>

          <%= if @save_message do %>
            <div
              id="save-message"
              class="border-b border-success/20 bg-success/10 px-4 py-2 text-sm text-success"
            >
              {@save_message}
            </div>
          <% end %>

          <div class="flex-1 overflow-hidden">
            <%= if @selected_file do %>
              <div class="h-full">
                <.form for={@editor_form} id="editor-form" phx-submit="save_file" class="hidden">
                  <input type="hidden" name="editor[content]" value={@file_content} />
                </.form>

                <div
                  id="code-editor"
                  phx-hook="CodeEditor"
                  phx-update="ignore"
                  data-content={@file_content}
                  data-path={@selected_file || ""}
                  class="h-full"
                >
                </div>
              </div>
            <% else %>
              <div
                id="editor-empty-state"
                class="flex h-full items-center justify-center px-6 text-sm text-base-content/60"
              >
                Select a file from the explorer, or ask the LLM about the current folder.
              </div>
            <% end %>
          </div>
        </section>

        <%= if @llm_modal_open? do %>
          <div
            id="llm-modal-overlay"
            class="fixed inset-0 z-40 bg-black/40"
            phx-click="close_llm"
          >
          </div>

          <div class="fixed inset-0 z-50 flex">
            <div
              id="llm-modal"
              class="llm-crt flex min-h-0 min-w-0 flex-1 flex-col overflow-hidden"
            >
              <div class="llm-crt-header flex shrink-0 items-center justify-between gap-3 px-4 py-3">
                <div class="min-w-0">
                  <div class="llm-crt-title text-sm font-semibold uppercase">Ask LLM</div>
                  <div class="llm-crt-muted truncate text-xs">
                    <span :if={@llm_provider != :venice}>
                      Local · {Llm.Profiles.current()} ·
                    </span>
                    <span :if={@llm_provider == :venice}>
                      Venice · remote · {Application.get_env(:llm, :venice_model)} ·
                    </span>
                    {EditorLlm.target_label(@cwd, @selected_file)}
                  </div>
                  <div
                    :if={EditorLlm.history_status_label(assigns)}
                    id="llm-history-status"
                    class="llm-crt-muted truncate text-xs"
                  >
                    {EditorLlm.history_status_label(assigns)}
                  </div>
                </div>

                <div class="flex items-center gap-2">
                  <button
                    id="clear-llm-conversation-button"
                    type="button"
                    phx-click="clear_llm_conversation"
                    class="llm-crt-button rounded px-3 py-2 text-sm transition"
                  >
                    Clear
                  </button>

                  <button
                    id="close-llm-button"
                    type="button"
                    phx-click="close_llm"
                    class="llm-crt-button rounded px-3 py-2 text-sm transition"
                  >
                    Close
                  </button>
                </div>
              </div>

              <div class="llm-crt-body flex min-h-0 flex-1 flex-col">
                <div class="shrink-0 space-y-1 px-4 py-2 text-xs" id="llm-controls">
                  <div :if={!@llm_loading?} class="flex flex-wrap items-center gap-2">
                    <button
                      :for={
                        {mode, label} <- [
                          {"investigate", "Investigate"},
                          {"plan", "Plan"},
                          {"implement", "Implement"}
                        ]
                      }
                      type="button"
                      id={"llm-mode-" <> mode}
                      phx-click="llm_mode"
                      phx-value-mode={mode}
                      aria-pressed={to_string(@llm_mode == mode)}
                      class={[
                        "llm-crt-button rounded px-2 py-1",
                        @llm_mode == mode && "font-bold underline"
                      ]}
                    >
                      {label}
                    </button>
                    <span :if={@llm_mode != "implement"}>Read-only tools</span>
                    <strong :if={@llm_mode == "implement"} class="text-amber-400">
                      Review each diff and command before it runs
                    </strong>
                  </div>
                  <div :if={@action_note} id="agent-action-note" role="status">{@action_note}</div>
                  <%= if @review_action do %>
                    <section
                      id="agent-approval"
                      class="my-2 space-y-2 rounded border border-amber-500 p-3"
                    >
                      <strong class="text-amber-400">
                        {cond do
                          @review_action.running -> "Running project command · 120s limit"
                          @review_action.kind == :edit -> "Review file changes"
                          true -> "Run project code with your user permissions?"
                        end}
                      </strong>
                      <p class="break-all">{@review_action.root}</p>
                      <p :if={@review_action.kind == :command}>
                        Commands can modify files outside this folder. Output goes to the active model.
                        Undo covers approved file edits only.
                      </p>
                      <pre dir="ltr" class="max-h-[28dvh] overflow-auto whitespace-pre text-xs">{@review_action.details}</pre>
                      <div class="flex gap-2">
                        <button
                          :if={!@review_action.running}
                          id="approve-agent-action"
                          type="button"
                          class="llm-crt-button rounded px-3 py-1"
                          phx-click="review_action"
                          phx-value-id={@review_action.id}
                          phx-value-decision="allow"
                        >
                          {if @review_action.kind == :edit, do: "Apply this diff", else: "Run once"}
                        </button>
                        <button
                          id="deny-agent-action"
                          type="button"
                          class="llm-crt-button rounded px-3 py-1"
                          phx-click="review_action"
                          phx-value-id={@review_action.id}
                          phx-value-decision="deny"
                        >
                          {if @review_action.running, do: "Cancel command", else: "Decline"}
                        </button>
                      </div>
                    </section>
                  <% end %>
                  <details :if={@project_result && !@review_action} id="project-task-result">
                    <summary class="cursor-pointer">
                      Last command · {@project_result["termination"]} · exit {inspect(
                        @project_result["exit_status"]
                      )}
                      {if @project_result["truncated"], do: " · output truncated"}
                    </summary>
                    <pre class="max-h-[22dvh] overflow-auto whitespace-pre-wrap">{@project_result["output"]}</pre>
                  </details>
                  <button
                    :if={@agent_undo != [] and not @llm_loading?}
                    id="undo-agent-edit"
                    class="llm-crt-button rounded px-2 py-1"
                    type="button"
                    disabled={@dirty?}
                    phx-click="undo_agent_edit"
                    phx-value-id={hd(@agent_undo).id}
                  >
                    Undo last edit · {hd(@agent_undo).path}
                  </button>
                  <div :if={@llm_stats[:mode]} id="llm-run-stats" class="llm-crt-muted">
                    {if @llm_loading?, do: "Running", else: "Last run"} · {@llm_stats.mode}
                    <span :if={@llm_stats[:calls]}>
                      · {@llm_stats.calls} requests · {@llm_stats.input} in / {@llm_stats.output} out
                      · USD {@llm_stats.usd} · {@llm_stats.diem} DIEM
                      · {@llm_stats.tools} tools · {@llm_stats.duplicates} repeated reads
                      <strong :if={@llm_stats.missing > 0}>Usage incomplete</strong>
                    </span>
                    <span :if={@llm_stats[:objectives]}>
                      · {if @llm_stats.evidence, do: "Symbrella evidence", else: "Basic investigation"}
                      <span :if={@llm_stats[:retention]}>
                        V7.5 · {@llm_stats.retained_count} retained lines
                      </span>
                      <span :if={@llm_stats[:v6] && !@llm_stats[:retention]}>
                        {if @llm_stats[:preflight], do: "V7.2", else: "V6"}
                      </span>
                      <span :if={@llm_stats[:v6]}>· {@llm_stats.reduced} compacted reads</span>
                      · {@llm_stats.quotes}/{@llm_stats.objectives} objectives with quotes
                      <span :if={@llm_stats[:preflight]}>
                        · {@llm_stats[:attempts] || 0} checkpoint calls, {@llm_stats[:rejected] || 0} rejected, {@llm_stats[
                          :final_quotes
                        ] || 0} added from final text
                      </span>
                    </span>
                    <span :if={@llm_stats[:preflight]} id="llm-index-stats">
                      · Local scan {@llm_stats.preflight.files} files
                      · Index {@llm_stats.preflight.queries} symbol queries, {@llm_stats.preflight.hits} candidates, {@llm_stats.preflight.misses} misses, {@llm_stats.preflight.errors} errors, {@llm_stats.preflight.refs} reference leads, {@llm_stats.preflight.agreements} matches, {@llm_stats.preflight.mismatches} possible mismatches
                    </span>
                    <span :if={@llm_stats[:citations]}>
                      <%= if @llm_stats.citations == 0 do %>
                        · No citations recognized
                      <% else %>
                        · {@llm_stats.covered}/{@llm_stats.citations} citations covered
                        <span :if={@llm_stats[:late_locations]}>
                          · {@llm_stats.late_locations} distinct ranges located afterward (excluded)
                        </span>
                      <% end %>
                    </span>
                  </div>
                </div>
                <% modal_messages = EditorLlm.modal_messages(assigns) %>

                <div id="llm-conversation-pane" class="min-h-0 flex-1 overflow-y-auto px-4 py-4">
                  <div
                    :if={modal_messages == []}
                    id="llm-conversation-empty"
                    class="llm-crt-muted flex min-h-full items-end text-sm"
                  >
                    Ask about the current file or folder.
                  </div>

                  <div
                    :if={modal_messages != []}
                    id="llm-message-list"
                    class="flex min-h-full flex-col justify-end gap-4"
                  >
                    <div
                      :for={message <- modal_messages}
                      id={"llm-message-#{message.id}"}
                      class={[
                        "min-w-0 max-w-full rounded px-3 py-2 text-sm leading-6 [overflow-wrap:anywhere]",
                        message.role == "user" && "llm-crt-user-message self-end",
                        message.role != "user" && "llm-crt-assistant-message w-full self-start",
                        message.pending? && "opacity-75"
                      ]}
                    >
                      <div class="llm-crt-muted mb-1 text-[0.68rem] uppercase">
                        {if message.role == "user", do: "You", else: "LLM"}
                      </div>

                      <%= if message.role == "assistant" do %>
                        <div class="llm-message-content space-y-4">
                          <%= for segment <- EditorLlm.response_segments(message.content) do %>
                            <%= case segment do %>
                              <% {:text, text} -> %>
                                <.markdown_text text={text} />
                              <% {:code, language, code} -> %>
                                <div class="llm-crt-code overflow-hidden rounded">
                                  <div class="llm-crt-code-header flex items-center justify-between px-4 py-2">
                                    <div class="llm-crt-muted text-xs uppercase">
                                      {if language == "", do: "code", else: language}
                                    </div>

                                    <button
                                      type="button"
                                      phx-click={
                                        JS.dispatch(
                                          "editor:copy",
                                          to: "#llm-code-#{code_dom_id("#{message.id}:#{code}")}"
                                        )
                                      }
                                      class="llm-crt-button rounded px-2 py-1 text-xs transition"
                                    >
                                      Copy
                                    </button>
                                  </div>

                                  <pre
                                    id={"llm-code-#{code_dom_id("#{message.id}:#{code}")}"}
                                    phx-hook="CopyCodeBlock"
                                    data-code={code}
                                    class="overflow-x-auto px-4 py-4 text-sm leading-6"
                                  ><code>{code}</code></pre>
                                </div>
                            <% end %>
                          <% end %>
                        </div>
                      <% else %>
                        <p class="whitespace-pre-wrap">{message.content}</p>
                      <% end %>
                    </div>
                  </div>
                </div>

                <div class="llm-crt-composer shrink-0 px-4 py-3">
                  <div
                    :if={EditorLlm.prompt_stats_label(@llm_context)}
                    id="llm-prompt-stats"
                    class="llm-crt-muted mb-2 text-xs"
                  >
                    {EditorLlm.prompt_stats_label(@llm_context)}
                  </div>

                  <%= if @llm_error do %>
                    <div id="llm-error" class="llm-crt-error mb-3 rounded px-3 py-3 text-sm">
                      {@llm_error}
                    </div>
                  <% end %>
                  <.form
                    for={@llm_form}
                    id="llm-form"
                    phx-hook="LlmComposer"
                    phx-submit="ask_llm"
                    phx-change="validate_llm"
                    phx-drop-target={if match?({:ok, _}, @llm_vision), do: @uploads.llm_image.ref}
                    class="space-y-3"
                  >
                    <.input
                      field={@llm_form[:question]}
                      id="llm-question"
                      type="text"
                      phx-debounce="blur"
                      placeholder="Ask about the current file or folder"
                      class="llm-crt-input w-full rounded px-3 py-2 text-sm outline-none transition"
                    />

                    <div class="flex items-center justify-end gap-3">
                      <LlmImage.picker
                        :if={match?({:ok, _}, @llm_vision)}
                        upload={@uploads.llm_image}
                        loading={@llm_loading?}
                      />
                      <p
                        :if={@llm_vision == :missing}
                        id="llm-vision-missing"
                        class="llm-crt-muted flex-1 text-xs"
                      >
                        Install the Bonsai Q8_0 vision projector and restart the model to attach images.
                      </p>
                      <button
                        id="submit-llm-button"
                        type="submit"
                        class="llm-crt-button rounded px-3 py-2 text-sm font-medium transition disabled:cursor-not-allowed disabled:opacity-50"
                        disabled={@llm_loading? or @uploads.llm_image.errors != []}
                      >
                        {if @llm_loading?, do: "Asking...", else: "Ask"}
                      </button>
                    </div>
                  </.form>
                </div>
              </div>
            </div>
          </div>
        <% end %>
      </main>
    </Layouts.app>
    """
  end

  defp code_dom_id(code) do
    :crypto.hash(:sha256, code)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  defp llm_request_assigns(assigns) do
    EditorLlm.request_assigns(assigns)
  end

  attr(:text, :string, required: true)

  defp markdown_text(assigns) do
    ~H"""
    <div class="space-y-3 text-sm leading-6 text-base-content">
      <%= for block <- markdown_blocks(@text) do %>
        <%= case block do %>
          <% {:heading, level, inlines} -> %>
            <div class={heading_class(level)}>
              <.markdown_inlines items={inlines} />
            </div>
          <% {:paragraph, inlines} -> %>
            <p>
              <.markdown_inlines items={inlines} />
            </p>
          <% {:ordered_list, items} -> %>
            <ol class="list-decimal space-y-1 pl-5">
              <li :for={item <- items}>
                <.markdown_inlines items={item} />
              </li>
            </ol>
          <% {:unordered_list, items} -> %>
            <ul class="list-disc space-y-1 pl-5">
              <li :for={item <- items}>
                <.markdown_inlines items={item} />
              </li>
            </ul>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp refresh_conversation_selector(socket) do
    update(socket, :conversation_list_version, &(&1 + 1))
  end

  attr(:items, :list, required: true)

  defp markdown_inlines(assigns) do
    ~H"""
    <%= for item <- @items do %>
      <%= case item do %>
        <% {:text, text} -> %>
          {EditorWeb.ChatText.decode(text)}
        <% {:code, code} -> %>
          <code class="rounded bg-base-200 px-1 py-0.5 font-mono text-[0.9em]">{code}</code>
        <% {:strong, children} -> %>
          <strong class="font-semibold">
            <.markdown_inlines items={children} />
          </strong>
      <% end %>
    <% end %>
    """
  end

  defp markdown_blocks(text) do
    text
    |> String.split("\n", trim: false)
    |> parse_markdown_blocks([], nil)
    |> Enum.reverse()
  end

  defp parse_markdown_blocks([], blocks, nil), do: blocks

  defp parse_markdown_blocks([], blocks, current_block) do
    push_markdown_block(blocks, current_block)
  end

  defp parse_markdown_blocks([line | rest], blocks, current_block) do
    trimmed_line = String.trim(line)

    cond do
      trimmed_line == "" ->
        parse_markdown_blocks(rest, push_markdown_block(blocks, current_block), nil)

      heading = Regex.run(~r/^(\#{1,3})\s+(.+)$/, trimmed_line) ->
        [_, marks, content] = heading

        blocks =
          blocks
          |> push_markdown_block(current_block)
          |> push_markdown_block({:heading, String.length(marks), content})

        parse_markdown_blocks(rest, blocks, nil)

      ordered_item = Regex.run(~r/^\d+\.\s+(.+)$/, trimmed_line) ->
        [_, content] = ordered_item

        case current_block do
          {:ordered_list, items} ->
            parse_markdown_blocks(rest, blocks, {:ordered_list, items ++ [content]})

          _ ->
            parse_markdown_blocks(
              rest,
              push_markdown_block(blocks, current_block),
              {:ordered_list, [content]}
            )
        end

      unordered_item = Regex.run(~r/^[-*]\s+(.+)$/, trimmed_line) ->
        [_, content] = unordered_item

        case current_block do
          {:unordered_list, items} ->
            parse_markdown_blocks(rest, blocks, {:unordered_list, items ++ [content]})

          _ ->
            parse_markdown_blocks(
              rest,
              push_markdown_block(blocks, current_block),
              {:unordered_list, [content]}
            )
        end

      true ->
        case current_block do
          {:paragraph, lines} ->
            parse_markdown_blocks(rest, blocks, {:paragraph, lines ++ [trimmed_line]})

          _ ->
            parse_markdown_blocks(
              rest,
              push_markdown_block(blocks, current_block),
              {:paragraph, [trimmed_line]}
            )
        end
    end
  end

  defp push_markdown_block(blocks, nil), do: blocks

  defp push_markdown_block(blocks, {:paragraph, lines}) do
    [{:paragraph, inline_tokens(Enum.join(lines, " "))} | blocks]
  end

  defp push_markdown_block(blocks, {:heading, level, content}) do
    [{:heading, level, inline_tokens(content)} | blocks]
  end

  defp push_markdown_block(blocks, {:ordered_list, items}) do
    [{:ordered_list, Enum.map(items, &inline_tokens/1)} | blocks]
  end

  defp push_markdown_block(blocks, {:unordered_list, items}) do
    [{:unordered_list, Enum.map(items, &inline_tokens/1)} | blocks]
  end

  defp inline_tokens(text) do
    Regex.split(~r/(\*\*.+?\*\*|`[^`]+`)/, text, include_captures: true, trim: false)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&markdown_inline/1)
  end

  defp markdown_inline("**" <> rest = value) do
    if String.ends_with?(value, "**") do
      content = String.slice(rest, 0, String.length(rest) - 2)
      {:strong, code_inlines(content)}
    else
      {:text, value}
    end
  end

  defp markdown_inline("`" <> rest = value) do
    if String.ends_with?(value, "`") do
      {:code, String.slice(rest, 0, String.length(rest) - 1)}
    else
      {:text, value}
    end
  end

  defp markdown_inline(text), do: {:text, text}

  defp code_inlines(text) do
    Regex.split(~r/(`[^`]+`)/, text, include_captures: true, trim: false)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&markdown_inline/1)
  end

  defp heading_class(1), do: "text-lg font-semibold"
  defp heading_class(2), do: "text-base font-semibold"
  defp heading_class(_level), do: "text-sm font-semibold"

  attr(:entry, :map, required: true)
  attr(:depth, :integer, required: true)
  attr(:selected_file, :string, default: nil)

  defp tree_node(assigns) do
    ~H"""
    <div id={"tree-node-#{@entry.dom_id}"}>
      <%= if @entry.type == :directory do %>
        <button
          id={"dir-toggle-#{@entry.dom_id}"}
          type="button"
          phx-click="toggle_dir"
          phx-value-path={@entry.path}
          data-context-folder-path={@entry.path}
          class="flex w-full items-center rounded-md px-2 py-1 text-left text-sm transition hover:bg-base-300"
          style={"padding-left: #{padding_left(@depth)}px"}
        >
          <span class="mr-2 inline-block w-4 text-center text-xs">
            {if @entry.expanded?, do: "▾", else: "▸"}
          </span>
          <span class="truncate">{@entry.name}</span>
        </button>

        <%= if @entry.expanded? do %>
          <div class="space-y-1">
            <%= for child <- @entry.children do %>
              <.tree_node entry={child} depth={@depth + 1} selected_file={@selected_file} />
            <% end %>
          </div>
        <% end %>
      <% else %>
        <button
          id={"file-entry-#{@entry.dom_id}"}
          type="button"
          phx-click="open_file"
          phx-value-path={@entry.path}
          data-context-file-path={@entry.path}
          class={[
            "flex w-full items-center rounded-md px-2 py-1 text-left text-sm transition hover:bg-base-300",
            @selected_file == @entry.path && "bg-base-300 font-medium"
          ]}
          style={"padding-left: #{padding_left(@depth)}px"}
        >
          <span class="mr-2 inline-block w-4 text-center text-xs">•</span>
          <span class="truncate">{@entry.name}</span>
        </button>
      <% end %>
    </div>
    """
  end

  defp base_assigns(socket, workspace_root, cwd) do
    socket
    |> assign(:conversation_list_version, 0)
    |> assign(:current_scope, nil)
    |> assign(:workspace_root, workspace_root)
    |> assign(:cwd, cwd)
    |> assign(:entries, load_entries(cwd, workspace_root))
    |> assign(:sidebar_mode, :files)
    |> EditorState.assign_defaults()
    |> assign(agent_undo: [], review_action: nil, action_note: nil, project_result: nil)
    |> assign(:folder_context_menu, nil)
    |> assign(:file_context_menu, nil)
    |> assign(:new_folder_form, to_form(%{"name" => ""}, as: :folder_action))
    |> assign(:new_file_form, to_form(%{"name" => ""}, as: :file_action))
    |> assign(:rename_file_form, to_form(%{"name" => ""}, as: :rename_file))
    |> assign(:file_search_form, to_form(%{"pattern" => ""}, as: :file_search))
    |> assign(:form, to_form(%{"folder_path" => cwd}, as: :explorer))
    |> assign(:editor_form, to_form(%{"content" => ""}, as: :editor))
    |> EditorLlm.assign_defaults(cwd)
    |> reset_llm_mode()
    |> WorkspaceProjects.assign_defaults()
    |> SettingsMenu.assign_defaults()
    |> assign(:cwd_git_status, nil)
    |> maybe_fetch_git_status(cwd)
  end

  defp maybe_fetch_git_status(socket, cwd) do
    if File.dir?(Path.join(cwd, ".git")) do
      socket
      |> assign(:cwd_git_status, nil)
      |> start_async({:git_status, cwd}, fn ->
        Editor.Workspaces.Git.status(%{local_path: cwd})
      end)
    else
      assign(socket, :cwd_git_status, nil)
    end
  end

  defp refresh_agent_file(socket, edit, body) do
    path = Path.join(edit.root, edit.path)

    socket =
      assign(socket, :entries, load_entries(socket.assigns.cwd, socket.assigns.workspace_root))

    if is_binary(body) and not socket.assigns.dirty? do
      EditorState.cache_file(path, body)

      if socket.assigns.selected_file == path,
        do: EditorState.apply_save(socket, body, "Updated on disk.", nil),
        else: socket
    else
      socket
    end
  end

  defp dismiss_review(socket) do
    if action = socket.assigns[:review_action] do
      send(action.worker, {:review_decision, action.id, :deny})
    end

    assign(socket, :review_action, nil)
  end

  defp reset_llm_mode(socket) do
    socket
    |> dismiss_review()
    |> assign(
      action_note: nil,
      project_result: nil,
      llm_mode: "investigate",
      llm_run_ref: nil,
      llm_stats: %{}
    )
  end

  defp reset_llm_conversation(socket, cwd),
    do: socket |> reset_llm_mode() |> LlmImage.clear() |> EditorLlm.reset_conversation(cwd)

  defp delete_active_llm_conversation(socket) do
    Llm.Conversation.delete(socket.assigns.llm_conversation_id)
    reset_active_llm_conversation(socket)
  end

  defp reset_active_llm_conversation(socket) do
    cwd = socket.assigns.cwd

    socket
    |> reset_llm_conversation(cwd)
    |> assign(:llm_loading?, false)
    |> assign(:llm_response, nil)
    |> assign(:llm_messages, [])
    |> assign(:llm_context, nil)
    |> assign(:llm_error, nil)
    |> assign(:llm_pending_question, nil)
    |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))
  end

  defp maybe_restore_selected_file(socket, nil), do: socket

  defp maybe_restore_selected_file(socket, path) do
    normalized_path = normalize_path(path, socket.assigns.cwd)

    case ensure_workspace_file(normalized_path, socket.assigns.workspace_root) do
      {:ok, normalized_path} ->
        case load_file_into_socket(socket, normalized_path) do
          {:ok, socket} -> socket
          {:error, _message, socket} -> socket
        end

      {:error, _message} ->
        socket
    end
  end

  defp load_file_into_socket(socket, path) do
    with {:ok, path} <- ensure_workspace_file(path, socket.assigns.workspace_root),
         {:ok, content} <- File.read(path) do
      EditorState.cache_file(path, content)

      related_files =
        related_file_paths(socket.assigns.cwd, path, content, socket.assigns.workspace_root)

      {:ok, EditorState.open_file(socket, path, content, related_files)}
    else
      {:error, message} when is_binary(message) ->
        {:error, message, socket}

      {:error, reason} ->
        {:error, "Could not open file: #{:file.format_error(reason)}", socket}
    end
  end

  defp toggle_directory(entries, path, workspace_root),
    do: Workspace.toggle_directory(entries, path, workspace_root)

  defp clear_editor(socket) do
    socket
    |> EditorState.clear()
    |> reset_llm_mode()
    |> assign(:llm_modal_open?, false)
    |> assign(:llm_loading?, false)
    |> assign(:llm_response, nil)
    |> assign(:llm_messages, [])
    |> assign(:llm_context, nil)
    |> assign(:llm_error, nil)
    |> assign(:llm_pending_question, nil)
    |> assign(:llm_form, to_form(%{"question" => ""}, as: :llm))
  end

  defp load_entries(path, workspace_root), do: Workspace.load_entries(path, workspace_root)

  defp load_entries_result(path, workspace_root),
    do: Workspace.load_entries_result(path, workspace_root)

  defp normalize_path(path, current_path), do: Workspace.normalize_path(path, current_path)

  defp validate_cwd(path, default_cwd, workspace_root),
    do: Workspace.validate_cwd(path, default_cwd, workspace_root)

  defp restore_llm_state(socket, modal_open?),
    do: EditorLlm.restore_modal_state(socket, modal_open?)

  defp search_file_pattern(socket, pattern) do
    trimmed_pattern = String.trim(pattern || "")

    cond do
      trimmed_pattern == "" ->
        {:noreply,
         socket
         |> assign(:related_files, [])
         |> assign(:file_search_form, to_form(%{"pattern" => pattern}, as: :file_search))
         |> assign(:error_message, "Enter a search pattern.")}

      true ->
        search_root =
          related_search_root(
            socket.assigns.cwd,
            socket.assigns.cwd,
            socket.assigns.workspace_root
          )

        matches = matching_file_paths(search_root, trimmed_pattern)

        {:noreply,
         socket
         |> assign(:related_files, matches)
         |> assign(:related_files_collapsed?, false)
         |> assign(:show_discovery_related_files?, true)
         |> assign(:file_search_form, to_form(%{"pattern" => pattern}, as: :file_search))
         |> assign(:error_message, nil)}
    end
  end

  defp create_child_folder(socket, name) do
    with {:ok, parent_path} <- context_menu_folder(socket),
         {:ok, child_path} <- child_path(parent_path, name),
         :ok <- File.mkdir(child_path) do
      {:noreply,
       socket
       |> refresh_explorer()
       |> assign(:folder_context_menu, nil)
       |> assign(:error_message, nil)}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error_message, message)}

      {:error, reason} ->
        {:noreply,
         assign(socket, :error_message, "Could not create folder: #{format_reason(reason)}")}
    end
  end

  defp create_child_file(socket, name) do
    with {:ok, parent_path} <- context_menu_folder(socket),
         {:ok, child_path} <- child_path(parent_path, name),
         {:ok, :ok} <- File.open(child_path, [:write, :exclusive], fn _file -> :ok end) do
      socket =
        socket
        |> refresh_explorer()
        |> assign(:folder_context_menu, nil)
        |> assign(:error_message, nil)

      case load_file_into_socket(socket, child_path) do
        {:ok, socket} ->
          {:noreply, socket}

        {:error, message, socket} ->
          {:noreply, assign(socket, :error_message, message)}
      end
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error_message, message)}

      {:error, reason} ->
        {:noreply,
         assign(socket, :error_message, "Could not create file: #{format_reason(reason)}")}
    end
  end

  defp delete_context_folder(socket) do
    with {:ok, path} <- context_menu_folder(socket),
         :ok <- ensure_not_root_folder(socket, path),
         :ok <- File.rmdir(path) do
      {:noreply,
       socket
       |> refresh_explorer()
       |> assign(:folder_context_menu, nil)
       |> assign(:error_message, nil)}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error_message, message)}

      {:error, reason} ->
        {:noreply,
         assign(
           socket,
           :error_message,
           "Could not delete folder: #{format_delete_reason(reason)}"
         )}
    end
  end

  defp rename_context_file(socket, name) do
    with {:ok, old_path} <- context_menu_file(socket),
         :ok <- ensure_file_can_change(socket, old_path, "rename"),
         {:ok, new_path} <- sibling_path(old_path, name),
         :ok <- File.rename(old_path, new_path) do
      socket =
        socket
        |> replace_open_tab_path(old_path, new_path)
        |> refresh_explorer()
        |> assign(:file_context_menu, nil)
        |> assign(:error_message, nil)

      if socket.assigns.selected_file == old_path do
        case load_file_into_socket(socket, new_path) do
          {:ok, socket} -> {:noreply, socket}
          {:error, message, socket} -> {:noreply, assign(socket, :error_message, message)}
        end
      else
        {:noreply, socket}
      end
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error_message, message)}

      {:error, reason} ->
        {:noreply,
         assign(socket, :error_message, "Could not rename file: #{format_reason(reason)}")}
    end
  end

  defp delete_context_file(socket) do
    with {:ok, path} <- context_menu_file(socket),
         :ok <- ensure_file_can_change(socket, path, "delete"),
         :ok <- File.rm(path) do
      {:noreply,
       socket
       |> close_deleted_file(path)
       |> refresh_explorer()
       |> assign(:file_context_menu, nil)
       |> assign(:error_message, nil)}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :error_message, message)}

      {:error, reason} ->
        {:noreply,
         assign(socket, :error_message, "Could not delete file: #{format_reason(reason)}")}
    end
  end

  defp context_menu_folder(%{assigns: %{folder_context_menu: %{path: path}}} = socket) do
    if context_folder?(socket, path) do
      {:ok, path}
    else
      {:error, "Right-click a folder inside the current workspace."}
    end
  end

  defp context_menu_folder(_socket), do: {:error, "Right-click a folder first."}

  defp context_menu_file(%{assigns: %{file_context_menu: %{path: path}}} = socket) do
    if context_file?(socket, path) do
      {:ok, path}
    else
      {:error, "Right-click a file inside the current workspace."}
    end
  end

  defp context_menu_file(_socket), do: {:error, "Right-click a file first."}

  defp context_folder?(socket, path),
    do: Workspace.context_folder?(path, socket.assigns.workspace_root)

  defp context_file?(socket, path),
    do: Workspace.context_file?(path, socket.assigns.workspace_root)

  defp child_path(parent_path, name), do: Workspace.child_path(parent_path, name)

  defp sibling_path(path, name), do: Workspace.sibling_path(path, name)

  defp ensure_file_can_change(socket, path, action) do
    if socket.assigns.selected_file == path and socket.assigns.dirty? do
      {:error, "Save or discard changes before you #{action} this file."}
    else
      :ok
    end
  end

  defp ensure_not_root_folder(socket, path),
    do: Workspace.ensure_not_root_folder(path, socket.assigns.workspace_root)

  defp path_within_root?(path, root_path), do: Workspace.path_within_root?(path, root_path)

  defp normalize_menu_coordinate(value) when is_integer(value), do: max(value, 0)

  defp normalize_menu_coordinate(value) when is_binary(value) do
    case Integer.parse(value) do
      {coordinate, _rest} -> max(coordinate, 0)
      :error -> 0
    end
  end

  defp normalize_menu_coordinate(_value), do: 0

  defp refresh_explorer(socket),
    do:
      assign(
        socket,
        :entries,
        Workspace.load_entries(socket.assigns.cwd, socket.assigns.workspace_root)
      )

  defp replace_open_tab_path(socket, old_path, new_path),
    do: EditorState.replace_open_tab_path(socket, old_path, new_path)

  defp close_deleted_file(socket, path),
    do: EditorState.close_file_tab(socket, path, &load_file_into_socket/2, &clear_editor/1)

  defp format_reason(:eexist), do: "already exists"
  defp format_reason(:enotempty), do: "folder is not empty"
  defp format_reason(reason) when is_atom(reason), do: :file.format_error(reason)
  defp format_reason(reason), do: inspect(reason)

  defp format_delete_reason(reason) when reason in [:eexist, :enotempty],
    do: "folder is not empty"

  defp format_delete_reason(reason), do: format_reason(reason)

  defp close_file_tab(socket, path),
    do: EditorState.close_file_tab(socket, path, &load_file_into_socket/2, &clear_editor/1)

  defp file_tab_dom_id(path) do
    :crypto.hash(:sha256, path)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  defp open_tab_label(path), do: Path.basename(path)

  # Runs in the LiveView when a file is opened. Related files are a help,
  # not a requirement: if discovery fails the file still opens, and the
  # failure is logged with its stacktrace so it can be fixed.
  defp related_file_paths(cwd, selected_path, content, workspace_root) do
    search_root = related_search_root(cwd, selected_path, workspace_root)

    selected_path
    |> Llm.ContextBuilder.related_file_paths_for_refactor(content, "", search_root)
    |> Enum.reject(&(&1 == selected_path))
    |> Enum.filter(&path_within_root?(&1, workspace_root))
  rescue
    exception ->
      Logger.error(
        "Related-file discovery failed for #{selected_path}; opening without it:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      []
  end

  defp related_file_label(_cwd, path), do: Path.basename(path)

  defp displayed_related_files(_selected_path, related_files, true)
       when is_list(related_files),
       do: related_files

  defp displayed_related_files(selected_path, related_files, false)
       when is_list(related_files) do
    Enum.filter(related_files, &strong_related_file?(selected_path, &1))
  end

  defp related_file_included?(socket, path),
    do: EditorLlm.related_file_included?(socket.assigns, path)

  defp related_file_included?(selected_path, path, overrides),
    do: EditorLlm.related_file_included?(selected_path, path, overrides)

  defp strong_related_file?(selected_path, path),
    do: EditorLlm.strong_related_file?(selected_path, path)

  defp related_file_reason(selected_path, path),
    do: EditorLlm.related_file_reason(selected_path, path)

  defp related_file_functions(selected_path, path),
    do: EditorLlm.related_file_functions(selected_path, path)

  defp padding_left(depth), do: 8 + depth * @indent_px

  defp selected_file_label(nil), do: "No file selected"
  defp selected_file_label(path), do: Path.basename(path)

  defp save_current_file(socket, content) do
    case socket.assigns.selected_file do
      nil ->
        {:noreply, assign(socket, :error_message, "No file selected.")}

      path ->
        with {:ok, path} <- ensure_within_workspace(path, socket.assigns.workspace_root),
             :ok <- File.write(path, content) do
          EditorState.cache_file(path, content)

          {:noreply,
           socket
           |> EditorState.apply_save(socket.assigns.file_content, "Saved.", nil)
           |> maybe_start_format(path)}
        else
          {:error, message} when is_binary(message) ->
            {:noreply, assign(socket, :error_message, message)}

          {:error, reason} ->
            {:noreply,
             assign(socket, :error_message, "Could not save file: #{:file.format_error(reason)}")}
        end
    end
  end

  # Formatting runs after the save is already confirmed, so the user never
  # waits on it. The result lands through handle_async with a stale check.
  defp maybe_start_format(socket, path) do
    if Editor.Formatter.formattable?(path) do
      start_async(socket, {:format_file, path}, fn ->
        Editor.Formatter.format(path)
      end)
    else
      socket
    end
  end

  defp conversation_title(%{messages: [%{content: content} | _]}) when is_binary(content) do
    content
    |> String.trim()
    |> case do
      "" -> "Untitled conversation"
      title -> title
    end
  end

  defp conversation_title(_conversation), do: "Untitled conversation"

  defp latest_assistant_message(%{messages: messages}) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(fn message -> Map.get(message, :role) == "assistant" end)
    |> case do
      %{content: content} when is_binary(content) -> content
      _ -> nil
    end
  end

  defp latest_assistant_message(_conversation), do: nil

  defp conversation_subtitle(conversation) do
    message_count = length(Map.get(conversation, :messages, []))
    current_file = Map.get(conversation, :current_file)

    parts =
      [
        "#{message_count} #{pluralize(message_count, "message")}",
        conversation_file_label(current_file)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))

    Enum.join(parts, " • ")
  end

  defp conversation_file_label(path) when is_binary(path), do: Path.basename(path)
  defp conversation_file_label(_path), do: nil

  defp conversation_dom_id(id) when is_binary(id) do
    :crypto.hash(:sha256, id)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 12)
  end

  defp conversation_list(project_id, _version) do
    Llm.Conversation.list_for_project(project_id)
  end

  defp pluralize(1, singular), do: singular
  defp pluralize(_count, singular), do: singular <> "s"
end
