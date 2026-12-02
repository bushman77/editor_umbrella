defmodule EditorWeb.LlmSourceAnalysisTest do
  # Regression for the ask_llm crash: `alias __MODULE__.Child` in a project
  # file raised Protocol.UndefinedError inside the LiveView process.
  use EditorWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias EditorWeb.EditorLlm

  @station """
  defmodule Sample.Station do
    alias __MODULE__.Dock
    use __MODULE__.Behaviour
    require __MODULE__.Macros

    defdelegate run(), to: __MODULE__.Worker

    def dock(ship), do: Dock.attach(ship)
  end
  """

  @dock """
  defmodule Sample.Station.Dock do
    def attach(ship), do: ship
  end
  """

  defp write_project(tmp_dir) do
    app_root = Path.join([tmp_dir, "apps", "sample"])
    station = Path.join([app_root, "lib", "station.ex"])
    dock = Path.join([app_root, "lib", "station", "dock.ex"])

    File.write!(Path.join(tmp_dir, "mix.exs"), "defmodule TempUmbrella.MixProject do\nend\n")
    File.mkdir_p!(Path.dirname(dock))
    File.write!(station, @station)
    File.write!(dock, @dock)

    %{app_root: app_root, station: station, dock: dock}
  end

  @tag :tmp_dir
  test "a file using __MODULE__ aliases opens and finds the module it uses", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    %{app_root: app_root, station: station, dock: dock} = write_project(tmp_dir)
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> form("#folder-search-form", explorer: %{folder_path: app_root})
    |> render_submit()

    view
    |> element(~s(button[phx-click="toggle_dir"][phx-value-path="#{Path.dirname(station)}"]))
    |> render_click()

    view
    |> element(~s(button[phx-click="open_file"][phx-value-path="#{station}"]))
    |> render_click()

    view |> element("#toggle-related-files-button") |> render_click()

    dock_id =
      :crypto.hash(:sha256, dock) |> Base.url_encode64(padding: false) |> binary_part(0, 12)

    assert has_element?(view, ~s([id="related-file-reason-#{dock_id}"]), "uses")
    assert has_element?(view, ~s([id="related-file-functions-#{dock_id}"]), "attach")
  end

  @tag :tmp_dir
  test "preparing a question about that file no longer raises", %{tmp_dir: tmp_dir} do
    %{app_root: app_root, station: station, dock: dock} = write_project(tmp_dir)

    assigns = %{
      llm_loading?: false,
      cwd: app_root,
      selected_file: station,
      related_files: [dock],
      related_file_context_overrides: %{},
      llm_conversation_id: nil,
      cached_open_files: [],
      open_tabs: [station]
    }

    assert {:ok, %{socket_updates: updates}} =
             EditorLlm.prepare_request(assigns, "How does docking work?")

    context = Keyword.fetch!(updates, :llm_context)
    assert context["file_count"] == 2
    refute Map.has_key?(context, "preview_error")
    assert EditorLlm.related_file_reason(station, dock) == "uses"
  end

  test "a failure while building the preview is logged and the question still goes out" do
    assigns = %{
      llm_loading?: false,
      cwd: "/workspace",
      selected_file: "/workspace/lib/a.ex",
      related_files: [],
      related_file_context_overrides: %{},
      llm_conversation_id: nil,
      # Not a list: stands in for any defect in the preview helpers.
      cached_open_files: :not_a_list,
      open_tabs: []
    }

    log =
      capture_log(fn ->
        assert {:ok, %{socket_updates: updates}} = EditorLlm.prepare_request(assigns, "why?")
        context = Keyword.fetch!(updates, :llm_context)
        assert context["question"] == "why?"
        assert is_binary(context["preview_error"])
      end)

    assert log =~ "Could not build the LLM context preview"
  end
end
