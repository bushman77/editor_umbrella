defmodule Llm.VisionTest do
  use ExUnit.Case, async: false

  alias Llm.{Budget, LlamaServer, Profiles, ToolLoop, Vision}

  @tag :tmp_dir
  test "the Bonsai projector is optional and never used by Qwen", %{tmp_dir: dir} do
    profiles = Application.fetch_env!(:llm, :profiles)
    original = Profiles.current()
    path = Path.join(dir, "projector with spaces.gguf")
    assert profiles["bonsai-2.5-27b"].mmproj == "~/models/Ternary-Bonsai-2.5-27B-mmproj-Q8_0.gguf"

    on_exit(fn -> Application.put_all_env(llm: [profiles: profiles, profile: original]) end)

    Application.put_all_env(
      llm: [
        profiles: put_in(profiles, ["bonsai-2.5-27b", :mmproj], path),
        profile: "bonsai-2.5-27b"
      ]
    )

    assert Vision.projector() == :missing
    refute "--mmproj" in LlamaServer.server_args()
    File.touch!(path)

    assert ["--mmproj", ^path, "--no-mmproj-offload", "--image-max-tokens", "1024" | _] =
             Enum.drop_while(LlamaServer.server_args(), &(&1 != "--mmproj"))

    Application.put_env(:llm, :profile, "qwen3-4b")
    assert Vision.projector() == :unsupported
    refute "--mmproj" in LlamaServer.server_args()
  end

  test "recognizes image bytes, rejects non-images and enforces the size limit" do
    assert {:ok, "data:image/jpeg;base64," <> _} =
             Vision.data_url(<<255, 216, 255, 224, 0, 16, "JFIF">>)

    assert {:error, _} = Vision.data_url("<svg></svg>")

    assert {:error, _} =
             Vision.data_url(<<255, 216, 255>> <> :binary.copy("a", Vision.max_bytes()))
  end

  test "multipart questions retain text and budget the image without tokenizing base64" do
    png = <<137, "PNG", 13, 10, 26, 10, 13::32, "IHDR", 1::32, 1::32>>
    assert {:ok, url} = Vision.data_url(png)
    assert url == "data:image/png;base64," <> Base.encode64(png)

    text = "Context\nUser question:\nWhat is visible?"
    assert Vision.content(text, nil) == text
    parts = Vision.content(text, url)
    assert [%{type: "text", text: ^text}, %{type: "image_url", image_url: %{url: ^url}}] = parts

    for content <- [parts, Jason.decode!(Jason.encode!(parts))] do
      message = %{role: "user", content: content}
      assert ToolLoop.original_question([message]) == "What is visible?"
      assert Budget.message_tokens(message, fn ^text -> 17 end) == 8 + 17 + 1024
    end
  end
end
