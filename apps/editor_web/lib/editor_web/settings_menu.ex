defmodule EditorWeb.SettingsMenu do
  @moduledoc """
  The ☰ settings menu at the bottom of the editor sidebar: theme, model
  profile, LLM tuning and llama-server status.

  Settings live in `Llm.Settings`; this module only renders them and keeps
  the LiveView state (`:settings_open?`, `:settings_form`, `:llm_status`,
  `:llama_restarting?`, `:llm_status_checking?`) consistent.

  `:llm_status` is also kept current in the background (see
  `check_status/1`) because the Ask LLM button shows it in colour.
  """

  use EditorWeb, :html

  import Phoenix.LiveView, only: [start_async: 3, connected?: 1]

  # How often the background status check runs: quickly while llama-server
  # is starting or offline, slower once it is ready.
  @status_check_busy_ms 2_000
  @status_check_ready_ms 5_000

  @type status_view :: %{
          label: String.t(),
          tone: :success | :warning | :error | :neutral,
          detail: String.t() | nil
        }

  # -- socket state ------------------------------------------------------------

  @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_defaults(socket) do
    socket
    |> assign(:llm_provider, Llm.backend())
    |> assign(:settings_open?, false)
    |> assign(:llama_restarting?, false)
    |> assign(:llm_status, %{})
    |> assign(:llm_status_checking?, false)
    |> assign(:project_index, nil)
    |> assign(:project_index_progress, nil)
    |> assign_form(Llm.Settings.current())
  end

  # -- project index -----------------------------------------------------------
  #
  # The index behind editor_find_references, editor_find_symbol and
  # editor_read_symbol. Building it was previously only reachable from iex, so
  # the tools reported not_indexed on any project the developer had not thought
  # to index by hand, and the model quietly fell back to searching text.

  @doc """
  The project a path belongs to, which is the root the index is keyed by.

  `Editor.ProjectRoot.find/1` walks up to the topmost `mix.exs`, so browsing
  into a sub-app still indexes and looks up the whole umbrella -- matching the
  root `Llm.Agent.Runner` puts in the request.
  """
  @spec index_root(String.t() | nil) :: String.t() | nil
  def index_root(nil), do: nil
  def index_root(cwd), do: Editor.ProjectRoot.find(cwd) || cwd

  @spec venice_profile?(String.t() | nil) :: boolean()
  def venice_profile?(profile_name) when is_binary(profile_name) do
    case Llm.Profiles.fetch(profile_name) do
      {:ok, %{backend: :venice}} -> true
      _ -> false
    end
  end

  def venice_profile?(_), do: false
  @doc "Reads the current index state for `cwd`'s project."
  @spec refresh_index(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def refresh_index(socket, cwd) do
    case index_root(cwd) do
      nil ->
        assign(socket, :project_index, nil)

      root ->
        case Editor.ProjectIndex.status(root) do
          {:ok, status} -> assign(socket, :project_index, status)
          {:error, reason} -> assign(socket, :project_index, %{root: root, error: reason})
        end
    end
  end

  @doc """
  Starts a background index run for `cwd`'s project and subscribes to its
  progress.

  Subscribing here rather than on mount keeps the cwd lifecycle out of it: the
  topic is per-root, and a run is the only time progress is broadcast. A
  subscription left over from an earlier root is harmless because
  `index_progress/3` ignores progress for anything but the current project.
  """
  @spec start_index(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def start_index(socket, cwd) do
    case index_root(cwd) do
      nil ->
        socket

      root ->
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Editor.PubSub, Editor.ProjectIndex.topic(root))
        end

        case Editor.ProjectIndex.start_index(root) do
          {:ok, _pid} ->
            assign(socket, :project_index_progress, %{
              root: root,
              phase: :analyzing,
              done: 0,
              total: nil,
              failed: 0
            })

          {:error, :already_running} ->
            socket

          # Task.Supervisor.start_child/2 can refuse for its own reasons
          # (:max_children); say so rather than crashing the LiveView.
          {:error, reason} ->
            Phoenix.LiveView.put_flash(
              socket,
              :error,
              "Could not start indexing: #{error_message(reason)}"
            )
        end
    end
  end

  @doc """
  Records broadcast progress, ignoring runs for any project but this one.

  On `:done` the counts are re-read, because progress carries the file tally
  and the panel shows modules and symbols.
  """
  @spec index_progress(Phoenix.LiveView.Socket.t(), map(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def index_progress(socket, %{root: root} = progress, cwd) do
    if same_project?(root, index_root(cwd)) do
      case progress do
        %{phase: :done} ->
          socket
          |> assign(:project_index_progress, nil)
          |> refresh_index(cwd)

        _still_running ->
          assign(socket, :project_index_progress, progress)
      end
    else
      socket
    end
  end

  def index_progress(socket, _progress, _cwd), do: socket

  # Editor.ProjectIndex.topic/1 keys the topic by Path.expand/1, so a run
  # started from iex as "~/proj" or "./proj" broadcasts on the same topic we
  # subscribed to but carries its own spelling of the root. Comparing the raw
  # strings would drop that progress on the floor.
  defp same_project?(_root, nil), do: false
  defp same_project?(root, current), do: Path.expand(root) == Path.expand(current)

  @doc false
  @spec index_view(map() | nil, map() | nil) :: status_view()
  def index_view(_status, %{phase: :analyzing, done: done, total: total})
      when is_integer(total) do
    %{label: "Indexing…", tone: :warning, detail: "#{done}/#{total} files"}
  end

  def index_view(_status, %{phase: :analyzing}),
    do: %{label: "Indexing…", tone: :warning, detail: nil}

  def index_view(nil, _progress),
    do: %{label: "Unknown", tone: :neutral, detail: "Open the menu to check."}

  def index_view(%{error: :not_indexed}, _progress),
    do: %{
      label: "Not indexed",
      tone: :neutral,
      detail: "The symbol tools will search text instead."
    }

  def index_view(%{error: reason}, _progress),
    do: %{label: "Unavailable", tone: :error, detail: error_message(reason)}

  def index_view(%{running?: true}, _progress),
    do: %{label: "Indexing…", tone: :warning, detail: nil}

  def index_view(%{status: "ready"} = status, _progress) do
    %{
      label: "Ready",
      tone: :success,
      detail: "#{status.modules} modules · #{status.symbols} symbols"
    }
  end

  def index_view(%{last_error: error}, _progress) when is_binary(error) and error != "",
    do: %{label: "Failed", tone: :error, detail: error}

  def index_view(%{status: state}, _progress) when is_binary(state),
    do: %{label: String.capitalize(state), tone: :warning, detail: nil}

  def index_view(_status, _progress), do: %{label: "Unknown", tone: :neutral, detail: nil}

  @doc false
  @spec indexing?(map() | nil, map() | nil) :: boolean()
  def indexing?(_status, %{phase: :analyzing}), do: true
  def indexing?(%{running?: true}, _progress), do: true
  def indexing?(_status, _progress), do: false

  @doc false
  @spec index_action_label(map() | nil) :: String.t()
  def index_action_label(%{status: "ready"}), do: "Reindex"
  def index_action_label(_status), do: "Index now"

  @spec open(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def open(socket, cwd \\ nil) do
    socket
    |> assign(:settings_open?, true)
    |> assign_form(Llm.Settings.current())
    |> refresh_status()
    |> refresh_index(cwd)
  end

  @spec assign_form(Phoenix.LiveView.Socket.t(), Llm.Settings.t()) ::
          Phoenix.LiveView.Socket.t()
  def assign_form(socket, settings) do
    params = %{
      "profile" => settings.profile || "",
      "temperature" => if(settings.temperature, do: to_string(settings.temperature), else: ""),
      "max_tool_rounds" => to_string(settings.max_tool_rounds),
      "venice_api_key" => settings[:venice_api_key] || ""
    }

    assign(socket, :settings_form, form(params, %{}))
  end

  @spec assign_errors(Phoenix.LiveView.Socket.t(), map(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_errors(socket, params, errors),
    do: assign(socket, :settings_form, form(params, errors))

  @spec refresh_status(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_status(socket) do
    backend = Llm.backend()
    status = Llm.status()

    socket
    |> assign(:llm_backend, backend)
    |> assign(:llm_status, status)
  end

  @doc "Restarts llama-server off the LiveView process; result arrives in handle_async."
  @spec restart(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def restart(%{assigns: %{llama_restarting?: true}} = socket), do: socket

  def restart(%{assigns: %{llm_provider: provider}} = socket) when provider != :http, do: socket

  def restart(socket) do
    socket
    |> assign(:llama_restarting?, true)
    |> start_async(:restart_llama_server, fn -> Llm.with_backend(:http, &Llm.restart_server/0) end)
  end

  @doc """
  Fetches llama-server status off the LiveView process; the result arrives
  in `handle_async(:llm_status_check, ...)`. A status call can wait while
  llama-server is starting, so it must never block the page. Does nothing
  while a check is already running or before the socket is connected.
  """
  @spec check_status(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def check_status(socket) do
    provider = socket.assigns.llm_provider

    if connected?(socket) and not socket.assigns.llm_status_checking? do
      socket
      |> assign(:llm_status_checking?, true)
      |> start_async(:llm_status_check, fn -> fetch_status(provider) end)
    else
      socket
    end
  end

  @doc "Stores a finished background check and schedules the next one."
  @spec status_checked(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def status_checked(socket, status) do
    status =
      if status[:backend] && status.backend != socket.assigns.llm_provider,
        do: socket.assigns.llm_status,
        else: status

    socket = assign(socket, llm_status: status, llm_status_checking?: false)

    if connected?(socket) do
      delay =
        if ask_llm_state(status, socket.assigns.llama_restarting?) == :ready,
          do: @status_check_ready_ms,
          else: @status_check_busy_ms

      Process.send_after(self(), :check_llm_status, delay)
    end

    socket
  end

  defp fetch_status(provider) do
    Llm.with_backend(provider, &Llm.status/0) |> Map.put(:backend, provider)
  catch
    :exit, _reason ->
      %{backend: provider, enabled?: true, ready?: false, error: :status_unavailable}
  end

  defp form(params, errors) do
    to_form(params,
      as: :settings,
      errors: Enum.map(errors, fn {field, message} -> {field, {message, []}} end)
    )
  end

  # -- pure presentation -----------------------------------------------------

  @doc """
  What the Ask LLM button shows: `:ready` (green) once the model answers,
  `:starting` (yellow) while it is launching, restarting or loading,
  `:offline` (red) otherwise, and `:unknown` before the first check.
  """
  @spec ask_llm_state(map(), boolean()) :: :ready | :starting | :offline | :unknown
  def ask_llm_state(_status, true = _restarting?), do: :starting
  def ask_llm_state(status, _restarting?) when map_size(status) == 0, do: :unknown
  def ask_llm_state(%{enabled?: false}, _restarting?), do: :offline
  def ask_llm_state(%{ready?: true}, _restarting?), do: :ready
  def ask_llm_state(%{starting?: true}, _restarting?), do: :starting
  def ask_llm_state(_status, _restarting?), do: :offline

  @doc "Text colour class for the Ask LLM button."
  @spec ask_llm_class(:ready | :starting | :offline | :unknown) :: String.t() | nil
  def ask_llm_class(:ready), do: "text-success"
  def ask_llm_class(:starting), do: "text-warning"
  def ask_llm_class(:offline), do: "text-error"
  def ask_llm_class(:unknown), do: nil

  @doc "Tooltip for the Ask LLM button."
  @spec ask_llm_title(map(), boolean()) :: String.t()
  def ask_llm_title(_status, true = _restarting?), do: "llama-server: restarting"

  def ask_llm_title(status, _restarting?) when map_size(status) == 0,
    do: "llama-server: checking…"

  def ask_llm_title(%{backend: :venice} = status, _restarting?),
    do: "Venice · " <> status_view(status).label

  def ask_llm_title(status, _restarting?) do
    case status_view(status) do
      %{label: label, detail: nil} -> "llama-server: #{label}"
      %{label: label, detail: detail} -> "llama-server: #{label} (#{detail})"
    end
  end

  @doc "How to describe a `Llm.status/0` map in the menu."
  @spec status_view(map()) :: status_view()
  def status_view(%{enabled?: false}),
    do: %{label: "Disabled", tone: :neutral, detail: "The local LLM is turned off in config."}

  def status_view(%{error: error}) when not is_nil(error),
    do: %{label: "Failed to start", tone: :error, detail: error_message(error)}

  def status_view(%{backend: :venice, ready?: true}),
    do: %{label: "Configured", tone: :success, detail: "Connection checked on request"}

  def status_view(%{backend: :venice, reason: reason}) do
    detail =
      case reason do
        :missing_venice_api_key -> "Enter Venice API key in Settings"
        :missing_venice_model -> "Select a Venice model profile in Settings"
        _ -> "Check Venice configuration"
      end

    %{label: "Unavailable", tone: :warning, detail: detail}
  end

  def status_view(%{ready?: true} = status) do
    detail =
      if Map.get(status, :started_by_app?, true),
        do: Map.get(status, :model_name),
        else: "#{Map.get(status, :model_name)} (started outside the editor)"

    %{label: "Ready", tone: :success, detail: detail}
  end

  def status_view(%{starting?: true} = status),
    do: %{label: "Loading model…", tone: :warning, detail: Map.get(status, :model_name)}

  def status_view(%{last_exit_status: code}) when is_integer(code),
    do: %{label: "Stopped", tone: :error, detail: "llama-server exited with status #{code}."}

  def status_view(_status), do: %{label: "Not running", tone: :neutral, detail: nil}

  @doc "A sentence for a llama-server start or restart error."
  @spec error_message(term()) :: String.t()
  def error_message({:executable_not_found, path}), do: "llama-server not found at #{path}"
  def error_message({:model_not_found, path}), do: "Model file not found: #{path}"

  def error_message({:spawn_failed, reason}),
    do: "Could not launch llama-server (#{inspect(reason)})"

  def error_message(:not_owned),
    do: "llama-server was started outside the editor. Restart it where you started it."

  def error_message(:llm_disabled), do: "The local LLM is turned off in config."
  def error_message(:status_unavailable), do: "The llama-server manager is not responding."
  def error_message(other), do: inspect(other)

  @spec profile_options() :: [{String.t(), String.t()}]
  def profile_options do
    Enum.map(Llm.Profiles.names(), fn name ->
      case Llm.Profiles.fetch(name) do
        {:ok, %{name: model}} -> {"#{name} · #{model}", name}
        :error -> {name, name}
      end
    end)
  end

  defp default_temperature do
    :llm |> Application.get_env(:sampling, []) |> Keyword.get(:temperature)
  end

  defp tone_class(:success), do: "badge-success"
  defp tone_class(:warning), do: "badge-warning"
  defp tone_class(:error), do: "badge-error"
  defp tone_class(:neutral), do: "badge-ghost"

  # -- component ---------------------------------------------------------------

  attr :provider, :atom, default: :http
  attr :busy, :boolean, default: true
  attr :open?, :boolean, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :status, :map, required: true
  attr :restarting?, :boolean, required: true
  attr :cwd, :string, default: nil
  attr :index, :map, default: nil
  attr :index_progress, :map, default: nil

  @spec settings_menu(map()) :: Phoenix.LiveView.Rendered.t()
  def settings_menu(assigns) do
    assigns =
      assigns
      |> assign(:index_view, index_view(assigns.index, assigns.index_progress))
      |> assign(:index_root, index_root(assigns.cwd))
      |> assign(:indexing?, indexing?(assigns.index, assigns.index_progress))
      |> assign(:index_action_label, index_action_label(assigns.index))
      |> assign(:view, status_view(assigns.status))
      |> assign(:profile_options, profile_options())
      |> assign(:default_temperature, default_temperature())
      |> assign(:env_profile, System.get_env("LLM_PROFILE"))
      |> assign(:env_rounds, System.get_env("LLM_MAX_TOOL_ROUNDS"))
      |> assign(:rounds, Llm.Settings.max_tool_rounds_range())

    ~H"""
    <div
      id="settings-menu"
      class="relative mt-auto border-t border-base-300 p-2"
      phx-click-away={@open? && "close_settings"}
    >
      <div
        :if={@open?}
        id="settings-panel"
        class="absolute bottom-full left-2 z-50 mb-2 max-h-[80dvh] w-80 overflow-y-auto rounded-box border border-base-300 bg-base-100 p-4 text-sm shadow-xl"
        phx-window-keydown="close_settings"
        phx-key="Escape"
      >
        <section id="theme-settings" class="mb-4">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            Appearance
          </h3>
          <Layouts.theme_toggle />
        </section>

        <section id="provider-settings" class="mb-4">
          <h3 class="mb-2 text-xs font-semibold uppercase text-base-content/60">
            Inference for this session
          </h3>
          <div class="flex gap-2">
            <button
              :for={{key, label} <- [{"local", "Local"}, {"venice", "Venice"}]}
              id={"provider-#{key}"}
              type="button"
              phx-click="select_provider"
              phx-value-provider={key}
              aria-pressed={to_string(key == "venice" == (@provider == :venice))}
              disabled={@busy or @restarting? or key == "venice" == (@provider == :venice)}
              class="btn btn-outline btn-sm flex-1"
            >
              {label}
            </button>
          </div>
          <p id="active-provider" class="mt-2 break-all font-medium">
            {if @provider == :venice,
              do: "Venice · #{Application.get_env(:llm, :venice_model) || "Model unset"}",
              else: "Local · #{Llm.Profiles.current()}"}
          </p>
          <p class="text-xs text-base-content/70">
            Switching starts a fresh chat. Venice sends prompts and workspace context remotely and may incur charges.
          </p>
        </section>

        <section id="model-settings" class="mb-4">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            Model
          </h3>
          <.form for={@form} id="settings-form" phx-submit="save_settings">
            <.input
              field={@form[:profile]}
              type="select"
              label="Profile"
              options={@profile_options}
            />
            <p
              :if={@env_profile}
              id="settings-env-profile-note"
              class="-mt-1 mb-2 text-xs text-warning"
            >
              LLM_PROFILE={@env_profile} is set, so it wins the next time the editor starts.
            </p>
            <p class="-mt-1 mb-2 text-xs text-base-content/60">
              {if venice_profile?(@form[:profile].value),
                do: "Venice model · API key required below.",
                else: "Changing the profile restarts llama-server and loads that model."}
            </p>
            <.input
              :if={venice_profile?(@form[:profile].value)}
              field={@form[:venice_api_key]}
              type="password"
              label="Venice API Key"
              placeholder="Enter your Venice API key"
            />
            <.input
              :if={!venice_profile?(@form[:profile].value)}
              field={@form[:temperature]}
              type="number"
              label="Temperature"
              step="0.05"
              min="0"
              max="2"
              placeholder={"profile default (#{@default_temperature || "server"})"}
            />
            <.input
              field={@form[:max_tool_rounds]}
              type="number"
              label="Max tool rounds per question"
              step="1"
              min={@rounds.first}
              max={@rounds.last}
            />
            <p :if={@env_rounds} class="-mt-1 mb-2 text-xs text-warning">
              LLM_MAX_TOOL_ROUNDS={@env_rounds} overrides saved rounds at startup if valid.
            </p>
            <button id="save-settings-button" type="submit" class="btn btn-primary btn-sm w-full">
              Save
            </button>
          </.form>
        </section>

        <section id="project-index-settings" class="mb-4">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            Project index
          </h3>
          <div id="project-index-status" class="mb-2 flex items-start gap-2">
            <span class={["badge badge-sm shrink-0", tone_class(@index_view.tone)]}>
              {@index_view.label}
            </span>
            <span
              :if={@index_view.detail}
              id="project-index-detail"
              class="break-all text-xs text-base-content/70"
            >
              {@index_view.detail}
            </span>
          </div>
          <p
            :if={@index_root}
            id="project-index-root"
            class="mb-2 break-all text-xs text-base-content/60"
          >
            {Path.basename(@index_root)}
          </p>
          <p :if={!@index_root} class="mb-2 text-xs text-base-content/60">
            Open a folder to index it.
          </p>
          <div class="flex gap-2">
            <button
              id="index-project-button"
              type="button"
              phx-click="index_project"
              disabled={@indexing? or is_nil(@index_root)}
              class="btn btn-outline btn-sm flex-1"
            >
              <.icon name="hero-circle-stack" class="size-4" />
              {@index_action_label}
            </button>
            <button
              id="refresh-project-index-button"
              type="button"
              phx-click="refresh_project_index"
              class="btn btn-ghost btn-sm"
              aria-label="Refresh index status"
              title="Refresh index status"
            >
              <.icon name="hero-arrow-path-rounded-square" class="size-4" />
            </button>
          </div>
          <p class="mt-2 text-xs text-base-content/60">
            Powers the symbol and reference tools. Without it they fall back to searching text.
          </p>
        </section>

        <section id="server-settings">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            {if @provider == :venice, do: "Venice API", else: "Local inference"}
          </h3>
          <div id="llm-status" class="mb-2 flex items-start gap-2">
            <span class={["badge badge-sm shrink-0", tone_class(@view.tone)]}>
              {if @restarting?, do: "Restarting…", else: @view.label}
            </span>
            <span
              :if={@view.detail}
              id="llm-status-detail"
              class="break-all text-xs text-base-content/70"
            >
              {@view.detail}
            </span>
          </div>
          <div class="flex gap-2">
            <button
              :if={@provider == :http}
              id="restart-llama-button"
              type="button"
              phx-click="restart_llama_server"
              disabled={@restarting?}
              class="btn btn-outline btn-sm flex-1"
            >
              <.icon name="hero-arrow-path" class="size-4" /> Restart
            </button>
            <button
              id="refresh-llm-status-button"
              type="button"
              phx-click="refresh_llm_status"
              class="btn btn-ghost btn-sm"
              aria-label="Refresh status"
              title="Refresh status"
            >
              <.icon name="hero-arrow-path-rounded-square" class="size-4" />
            </button>
          </div>
        </section>
      </div>

      <button
        id="settings-menu-button"
        type="button"
        phx-click="toggle_settings"
        aria-expanded={to_string(@open?)}
        aria-controls="settings-panel"
        class="btn btn-ghost btn-sm w-full justify-start gap-2"
      >
        <.icon name="hero-bars-3" class="size-5" /> Settings
      </button>
    </div>
    """
  end
end
