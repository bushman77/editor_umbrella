defmodule EditorWeb.SettingsMenu do
  @moduledoc """
  The ☰ settings menu at the bottom of the editor sidebar: theme, model
  profile, LLM tuning and llama-server status.

  Settings live in `Llm.Settings`; this module only renders them and keeps
  the LiveView state (`:settings_open?`, `:settings_form`, `:llm_status`,
  `:llama_restarting?`) consistent.
  """

  use EditorWeb, :html

  import Phoenix.LiveView, only: [start_async: 3, connected?: 1]

  @status_poll_ms 2_000
  # A 35B model can take a couple of minutes to load from disk.
  @status_poll_attempts 90

  @type status_view :: %{
          label: String.t(),
          tone: :success | :warning | :error | :neutral,
          detail: String.t() | nil
        }

  # -- socket state ------------------------------------------------------------

  @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_defaults(socket) do
    socket
    |> assign(:settings_open?, false)
    |> assign(:llama_restarting?, false)
    |> assign(:llm_status, %{})
    |> assign_form(Llm.Settings.current())
  end

  @spec open(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket) do
    socket
    |> assign(:settings_open?, true)
    |> assign_form(Llm.Settings.current())
    |> refresh_status()
  end

  @spec assign_form(Phoenix.LiveView.Socket.t(), Llm.Settings.t()) ::
          Phoenix.LiveView.Socket.t()
  def assign_form(socket, settings) do
    params = %{
      "profile" => settings.profile || "",
      "temperature" => if(settings.temperature, do: to_string(settings.temperature), else: ""),
      "max_tool_rounds" => to_string(settings.max_tool_rounds)
    }

    assign(socket, :settings_form, form(params, %{}))
  end

  @spec assign_errors(Phoenix.LiveView.Socket.t(), map(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_errors(socket, params, errors),
    do: assign(socket, :settings_form, form(params, errors))

  @spec refresh_status(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_status(socket), do: assign(socket, :llm_status, fetch_status())

  @doc "Restarts llama-server off the LiveView process; result arrives in handle_async."
  @spec restart(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def restart(%{assigns: %{llama_restarting?: true}} = socket), do: socket

  def restart(socket) do
    socket
    |> assign(:llama_restarting?, true)
    |> start_async(:restart_llama_server, fn -> Llm.restart_server() end)
  end

  @doc "Polls status every few seconds while the model is still loading."
  @spec schedule_status_poll(Phoenix.LiveView.Socket.t(), non_neg_integer()) ::
          Phoenix.LiveView.Socket.t()
  def schedule_status_poll(socket, attempts \\ @status_poll_attempts) do
    if connected?(socket) and attempts > 0 do
      Process.send_after(self(), {:poll_llm_status, attempts - 1}, @status_poll_ms)
    end

    socket
  end

  @spec still_starting?(map()) :: boolean()
  def still_starting?(status), do: Map.get(status, :starting?, false) == true

  defp fetch_status do
    Llm.status()
  catch
    :exit, _reason -> %{enabled?: true, ready?: false, error: :status_unavailable}
  end

  defp form(params, errors) do
    to_form(params,
      as: :settings,
      errors: Enum.map(errors, fn {field, message} -> {field, {message, []}} end)
    )
  end

  # -- pure presentation -----------------------------------------------------

  @doc "How to describe a `Llm.status/0` map in the menu."
  @spec status_view(map()) :: status_view()
  def status_view(%{enabled?: false}),
    do: %{label: "Disabled", tone: :neutral, detail: "The local LLM is turned off in config."}

  def status_view(%{error: error}) when not is_nil(error),
    do: %{label: "Failed to start", tone: :error, detail: error_message(error)}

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

  attr :open?, :boolean, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :status, :map, required: true
  attr :restarting?, :boolean, required: true

  @spec settings_menu(map()) :: Phoenix.LiveView.Rendered.t()
  def settings_menu(assigns) do
    assigns =
      assigns
      |> assign(:view, status_view(assigns.status))
      |> assign(:profile_options, profile_options())
      |> assign(:default_temperature, default_temperature())
      |> assign(:env_profile, System.get_env("LLM_PROFILE"))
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
        class="absolute bottom-full left-2 z-50 mb-2 w-80 rounded-box border border-base-300 bg-base-100 p-4 text-sm shadow-xl"
        phx-window-keydown="close_settings"
        phx-key="Escape"
      >
        <section id="theme-settings" class="mb-4">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            Appearance
          </h3>
          <Layouts.theme_toggle />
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
              Changing the profile restarts llama-server and loads that model.
            </p>
            <.input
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
            <button id="save-settings-button" type="submit" class="btn btn-primary btn-sm w-full">
              Save
            </button>
          </.form>
        </section>

        <section id="server-settings">
          <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
            llama-server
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
