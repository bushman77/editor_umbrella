defmodule LlmServer do
  @moduledoc """
  A local, OpenAI-compatible inference server backed by Bumblebee (Axon) on
  EXLA, in place of llama.cpp's `llama-server`.

  It answers on `127.0.0.1:8000`, the address `Llm.Client` already posts to,
  so the editor's request path -- `Llm.tool_chat/2` -> `Llm.ToolLoop` ->
  `Llm.Client` -> `Llm.ToolRouter` -- is unchanged.

  See `README.md` in this app for how to turn it on, what it costs in VRAM,
  and what it cannot do that llama.cpp can.
  """

  @doc "Whether the model is loaded and the server can answer."
  @spec ready?() :: boolean()
  def ready?, do: status().ready?

  @doc """
  Serving status: `:ready?`, `:loading?`, `:error`, `:model_id` and the
  compiled limits. A missing model shows up here, not as a crash.
  """
  @spec status() :: map()
  def status, do: LlmServer.Config.serving_module().status()

  @doc "The model id reported by `/v1/models`."
  @spec model_id() :: String.t()
  def model_id, do: LlmServer.Config.model_id()

  @doc "The base URL the server listens on."
  @spec base_url() :: String.t()
  def base_url, do: "http://#{LlmServer.Config.host()}:#{LlmServer.Config.port()}"
end
