defmodule Llm.ClientBehaviour do
  @moduledoc """
  The contract `Llm.ToolLoop` dispatches through via its `:client` option.

  `Llm.Client` (HTTP to llama-server), `Llm.CppClient` (in-process NIFs) and
  the test `ScriptedClient` all satisfy it. The loop only ever needs
  `chat_completion/2`; `chat/2` is here because callers outside the loop use
  it for single-shot prompts.
  """

  @doc """
  Returns the assistant's turn as a map with `:content`, `:finish_reason`,
  `:tool_calls`, `:message` and `:raw`.

  `:tool_calls` is a list of `%{id:, type:, name:, arguments:, raw:}` with
  `arguments` already decoded to a map. `:message` is the assistant message in
  wire shape, ready to replay. `:raw` is the backend's own response body.
  """
  @callback chat_completion(messages :: [map()], opts :: keyword()) ::
              {:ok, map()} | {:error, term()}

  @doc "The assistant's reply text only."
  @callback chat(messages :: [map()], opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}

  @optional_callbacks chat: 2
end
