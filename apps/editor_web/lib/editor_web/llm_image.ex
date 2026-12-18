defmodule EditorWeb.LlmImage do
  @moduledoc "Single-turn image attachments for the editor chat."

  use EditorWeb, :html
  import Phoenix.LiveView, only: [allow_upload: 3, cancel_upload: 3, consume_uploaded_entry: 3]

  alias Llm.Vision
  alias Phoenix.LiveView.Socket

  @spec init(Socket.t()) :: Socket.t()
  def init(socket) do
    socket
    |> allow_upload(:llm_image,
      accept: ~w(image/png image/jpeg),
      max_entries: 1,
      max_file_size: Vision.max_bytes()
    )
    |> refresh()
  end

  @spec refresh(Socket.t()) :: Socket.t()
  def refresh(socket), do: assign(socket, :llm_vision, Vision.projector())

  @spec clear(Socket.t()) :: Socket.t()
  def clear(socket) do
    Enum.reduce(socket.assigns.uploads.llm_image.entries, socket, fn entry, socket ->
      cancel_upload(socket, :llm_image, entry.ref)
    end)
  end

  @spec consume(Socket.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def consume(socket) do
    case socket.assigns.uploads.llm_image.entries do
      [] ->
        {:ok, nil}

      [%{valid?: true, done?: true} = entry] ->
        if match?({:ok, _}, Vision.projector()) do
          consume_uploaded_entry(socket, entry, fn %{path: path} ->
            case File.read(path) do
              {:ok, bytes} -> {:ok, Vision.data_url(bytes)}
              {:error, _} -> {:ok, {:error, "Couldn't read the image. Try attaching it again."}}
            end
          end)
        else
          {:error,
           "Vision is unavailable. Remove the image or restart Bonsai with its projector."}
        end

      _ ->
        {:error, "Finish uploading one PNG or JPEG before sending."}
    end
  end

  attr :upload, Phoenix.LiveView.UploadConfig, required: true
  attr :loading, :boolean, required: true

  @spec picker(map()) :: Phoenix.LiveView.Rendered.t()
  def picker(assigns) do
    ~H"""
    <div id="llm-image-picker" class="min-w-0 flex-1">
      <.live_file_input upload={@upload} class="hidden" disabled={@loading} aria-label="Attach image" />
      <div :if={@upload.entries == []} class="flex items-center gap-2">
        <button
          type="button"
          id="attach-llm-image"
          class="llm-crt-button inline-flex items-center gap-1.5 rounded px-3 py-2 text-sm"
          phx-click={JS.dispatch("click", to: "##{@upload.ref}")}
          disabled={@loading}
        >
          <.icon name="hero-paper-clip" class="size-4" /> Attach
        </button>
        <span class="llm-crt-muted hidden text-xs sm:inline">
          Paste or drop a PNG or JPEG · 8 MB max
        </span>
      </div>
      <div
        :for={entry <- @upload.entries}
        class="flex items-center gap-3"
        id={"llm-image-#{entry.ref}"}
      >
        <.live_img_preview
          :if={entry.valid?}
          entry={entry}
          class="h-14 w-20 rounded object-contain bg-black/40"
          alt="Attached image"
        />
        <div class="min-w-0 flex-1 text-xs">
          <p class="truncate">{entry.client_name}</p>
          <p :if={entry.valid?} class="llm-crt-muted">This message only</p>
          <p :for={error <- upload_errors(@upload, entry)} role="alert" class="llm-crt-error">
            {error_message(error)}
          </p>
        </div>
        <button
          type="button"
          id={"remove-llm-image-#{entry.ref}"}
          class="llm-crt-button rounded p-2"
          aria-label="Remove image"
          phx-click="remove_llm_image"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
      <p :for={error <- upload_errors(@upload)} class="llm-crt-error text-xs" role="alert">
        {error_message(error)}
      </p>
    </div>
    """
  end

  defp error_message(:too_large), do: "Choose an image up to 8 MB."
  defp error_message(:too_many_files), do: "Attach one image per message."
  defp error_message(_), do: "Choose a PNG or JPEG image."
end
