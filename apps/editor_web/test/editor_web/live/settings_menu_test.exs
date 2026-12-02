defmodule EditorWeb.SettingsMenuTest do
  # Not async: saving settings changes :llm application env and the settings file.
  use EditorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EditorWeb.SettingsMenu

  setup do
    keys = [:temperature, :max_tool_rounds, :profile]
    saved = Map.new(keys, &{&1, Application.fetch_env(:llm, &1)})

    on_exit(fn ->
      File.rm(Llm.Settings.path())

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    :ok
  end

  describe "settings menu" do
    test "opens from the sidebar button and closes again", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#editor-sidebar #settings-menu-button[aria-expanded=false]")
      refute has_element?(view, "#settings-panel")

      view |> element("#settings-menu-button") |> render_click()

      assert has_element?(view, "#settings-menu-button[aria-expanded=true]")
      assert has_element?(view, "#settings-panel #theme-settings")
      assert has_element?(view, "#settings-panel #settings-form select#settings_profile")
      assert has_element?(view, "#settings-panel #settings_temperature")
      assert has_element?(view, "#settings-panel #settings_max_tool_rounds")
      assert has_element?(view, "#settings-panel #llm-status")
      assert has_element?(view, "#settings-panel #restart-llama-button")

      view |> element("#settings-menu-button") |> render_click()
      refute has_element?(view, "#settings-panel")
    end

    test "lists every configured model profile", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#settings-menu-button") |> render_click()

      for name <- Llm.Profiles.names() do
        assert has_element?(view, ~s(#settings_profile option[value="#{name}"]))
      end
    end

    test "rejects invalid values and keeps the panel open", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#settings-menu-button") |> render_click()

      html =
        view
        |> form("#settings-form",
          settings: %{temperature: "5", max_tool_rounds: "99"}
        )
        |> render_submit()

      assert html =~ "must be a number from 0.0 to 2.0"
      assert html =~ "must be a whole number from 1 to 12"
      assert has_element?(view, "#settings-panel")
      refute File.exists?(Llm.Settings.path())
    end

    test "saves temperature and tool rounds without restarting llama-server", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#settings-menu-button") |> render_click()

      html =
        view
        |> form("#settings-form",
          settings: %{profile: Llm.Profiles.current(), temperature: "0.4", max_tool_rounds: "8"}
        )
        |> render_submit()

      assert html =~ "Settings saved."
      refute html =~ "Restarting llama-server"

      assert %{temperature: 0.4, max_tool_rounds: 8} = Llm.Settings.load()
      assert Llm.Sampling.value(:temperature) == 0.4
      assert Llm.Settings.max_tool_rounds() == 8
    end
  end

  describe "status_view/1" do
    test "explains each llama-server state" do
      assert %{label: "Ready", tone: :success, detail: "Org/Model"} =
               SettingsMenu.status_view(%{
                 ready?: true,
                 started_by_app?: true,
                 model_name: "Org/Model"
               })

      assert %{label: "Ready", detail: "Org/Model (started outside the editor)"} =
               SettingsMenu.status_view(%{
                 ready?: true,
                 started_by_app?: false,
                 model_name: "Org/Model"
               })

      assert %{label: "Loading model…", tone: :warning} =
               SettingsMenu.status_view(%{
                 ready?: false,
                 starting?: true,
                 error: nil,
                 model_name: "M"
               })

      assert %{label: "Failed to start", tone: :error, detail: "Model file not found: /m.gguf"} =
               SettingsMenu.status_view(%{ready?: false, error: {:model_not_found, "/m.gguf"}})

      assert %{label: "Stopped", detail: "llama-server exited with status 1."} =
               SettingsMenu.status_view(%{ready?: false, error: nil, last_exit_status: 1})

      assert %{label: "Disabled"} = SettingsMenu.status_view(%{enabled?: false})
      assert %{label: "Not running"} = SettingsMenu.status_view(%{ready?: false, error: nil})
    end

    test "error messages name the missing file" do
      assert SettingsMenu.error_message({:executable_not_found, "/x/llama-server"}) ==
               "llama-server not found at /x/llama-server"

      assert SettingsMenu.error_message(:not_owned) =~ "started outside the editor"
    end
  end
end
