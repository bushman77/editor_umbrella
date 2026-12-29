defmodule EditorWeb.ChatText do
  @moduledoc "Decode numeric references in prose only. The result remains ordinary HEEx-escaped text."

  @spec decode(String.t()) :: String.t()
  def decode(text) do
    Regex.replace(~r/&#([xX][0-9a-fA-F]{1,6}|[0-9]{1,7});/, text, fn original, digits ->
      n =
        case digits do
          <<prefix, hex::binary>> when prefix in [?x, ?X] -> String.to_integer(hex, 16)
          other -> String.to_integer(other)
        end

      if n in 32..126 or (n in 160..0x10FFFF and n not in 0xD800..0xDFFF) do
        <<n::utf8>>
      else
        original
      end
    end)
  end
end
