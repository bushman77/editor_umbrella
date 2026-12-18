defmodule Llm.Vision do
  @moduledoc """
  Optional local vision projector and single-turn image content for llama.cpp.
  """

  @image_tokens 1_024
  @max_bytes 8 * 1_024 * 1_024

  @spec image_tokens() :: pos_integer()
  def image_tokens, do: @image_tokens

  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @spec projector() :: {:ok, String.t()} | :missing | :unsupported
  def projector do
    case Llm.Profiles.fetch(Llm.Profiles.current()) do
      {:ok, %{mmproj: path}} when is_binary(path) ->
        expanded = Path.expand(path)
        if File.regular?(expanded), do: {:ok, expanded}, else: :missing

      _ ->
        :unsupported
    end
  end

  @spec server_args() :: [String.t()]
  def server_args do
    case projector() do
      {:ok, path} ->
        ["--mmproj", path, "--no-mmproj-offload", "--image-max-tokens", to_string(@image_tokens)]

      _ ->
        []
    end
  end

  @doc "Build a data URL from uploaded bytes, ignoring the browser's filename and MIME claim."
  @spec data_url(binary()) :: {:ok, String.t()} | {:error, String.t()}
  def data_url(bytes) when byte_size(bytes) > @max_bytes,
    do: {:error, "Choose an image up to 8 MB."}

  def data_url(<<137, "PNG", 13, 10, 26, 10, 13::32, "IHDR", _::binary>> = bytes),
    do: encode("image/png", bytes)

  def data_url(<<255, 216, 255, _::binary>> = bytes), do: encode("image/jpeg", bytes)
  def data_url(_), do: {:error, "Choose a PNG or JPEG image."}

  defp encode(type, bytes), do: {:ok, "data:#{type};base64," <> Base.encode64(bytes)}

  @spec content(String.t(), String.t() | nil) :: String.t() | [map()]
  def content(text, nil), do: text

  def content(text, "data:image/" <> _ = url) do
    [%{type: "text", text: text}, %{type: "image_url", image_url: %{url: url}}]
  end
end
