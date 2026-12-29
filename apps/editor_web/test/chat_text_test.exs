defmodule EditorWeb.ChatTextTest do
  use ExUnit.Case, async: true

  test "numeric entities decode once into ordinary escaped text" do
    assert EditorWeb.ChatText.decode("Hello&#x20;&#x77;orld&#33;") == "Hello world!"
    assert EditorWeb.ChatText.decode("&#xD800;&#0;&#x110000;") == "&#xD800;&#0;&#x110000;"
    assert EditorWeb.ChatText.decode("&#38;#x54;") == "&#x54;"

    assert {:safe, escaped} =
             Phoenix.HTML.html_escape(EditorWeb.ChatText.decode("&#60;script&#62;"))

    assert IO.iodata_to_binary(escaped) == "&lt;script&gt;"
  end
end
