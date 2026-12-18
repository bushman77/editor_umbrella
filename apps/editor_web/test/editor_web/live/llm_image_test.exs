defmodule EditorWeb.LlmImageTest do
  use EditorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
       )

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    saved = Application.get_all_env(:llm)
    on_exit(fn -> Application.put_all_env(llm: saved) end)
    projector = Path.join(dir, "mmproj.gguf")
    File.touch!(projector)
    profiles = put_in(saved[:profiles], ["bonsai-2.5-27b", :mmproj], projector)
    Application.put_env(:llm, :profiles, profiles)
    :ok = Llm.Profiles.activate("bonsai-2.5-27b")
    %{projector: projector}
  end

  defp open_chat(conn) do
    {:ok, view, _} = live(conn, ~p"/")
    view |> element("#open-llm-button") |> render_click()
    view
  end

  defp attach(view, bytes) do
    upload =
      file_input(view, "#llm-form", :llm_image, [
        %{name: "shot.png", type: "image/png", content: bytes}
      ])

    render_upload(upload, "shot.png")
  end

  test "missing projector and text profiles keep the question field", %{
    conn: conn,
    projector: path
  } do
    File.rm!(path)
    view = open_chat(conn)
    assert has_element?(view, "#llm-vision-missing")
    refute has_element?(view, "#attach-llm-image")
    assert has_element?(view, "#llm-question")
    view |> element("#close-llm-button") |> render_click()
    Application.put_env(:llm, :profile, "qwen3-4b")
    view |> element("#open-llm-button") |> render_click()
    refute has_element?(view, "#llm-image-picker")
    refute has_element?(view, "#llm-vision-missing")
  end

  test "previews and discards an attachment on removal or close", %{conn: conn} do
    view = open_chat(conn)
    assert has_element?(view, "#llm-form[phx-drop-target] #attach-llm-image")
    attach(view, @png)
    assert has_element?(view, "#llm-image-picker img")
    view |> element("[aria-label='Remove image']") |> render_click()
    refute has_element?(view, "#llm-image-picker img")
    attach(view, @png)
    view |> element("#close-llm-button") |> render_click()
    view |> element("#open-llm-button") |> render_click()
    refute has_element?(view, "#llm-image-picker img")
  end

  test "rejects disguised files before calling the model", %{conn: conn} do
    view = open_chat(conn)
    attach(view, "not a png")
    view |> form("#llm-form", llm: %{question: "explain"}) |> render_submit()
    assert has_element?(view, "#llm-error", "Choose a PNG or JPEG")
  end

  test "sends the image once and keeps it out of the next request", %{conn: conn} do
    owner = self()

    plug = fn conn, _ ->
      {:ok, payload, conn} = read_body(conn)

      body =
        case conn.request_path do
          "/health" ->
            %{status: "ok"}

          "/tokenize" ->
            %{tokens: [1, 2]}

          "/v1/chat/completions" ->
            send(owner, {:request, Jason.decode!(payload)})

            %{
              choices: [
                %{message: %{role: "assistant", content: "Image received"}, finish_reason: "stop"}
              ]
            }
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:llm, :port, port)
    view = open_chat(conn)
    attach(view, @png)
    view |> form("#llm-form", llm: %{question: "Explain the screenshot"}) |> render_submit()
    render_async(view, 5_000)

    assert_receive {:request,
                    %{
                      "messages" => messages,
                      "model" => "Ternary-Bonsai-2.5-27B-PTQ1_0",
                      "max_tokens" => 3072
                    }}

    assert [
             %{"type" => "text", "text" => text},
             %{"type" => "image_url", "image_url" => %{"url" => url}}
           ] = List.last(messages)["content"]

    assert text =~ "Explain the screenshot"
    assert url == "data:image/png;base64," <> Base.encode64(@png)
    refute has_element?(view, "#llm-image-picker img")
    assert has_element?(view, "#llm-message-list", "Image received")

    view |> form("#llm-form", llm: %{question: "Continue"}) |> render_submit()
    render_async(view, 5_000)
    assert_receive {:request, %{"messages" => follow_up}}
    assert is_binary(List.last(follow_up)["content"])
    refute Jason.encode!(follow_up) =~ "data:image/"

    attach(view, @png)
    view |> form("#llm-form", llm: %{question: ""}) |> render_submit()
    render_async(view, 5_000)
    assert_receive {:request, %{"messages" => image_only}}
    assert [%{"text" => prompt}, %{"type" => "image_url"}] = List.last(image_only)["content"]
    assert prompt =~ "Describe this image."
  end
end
