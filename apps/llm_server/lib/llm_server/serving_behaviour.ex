defmodule LlmServer.ServingBehaviour do
  @moduledoc """
  The contract `LlmServer.Router` dispatches through.

  `LlmServer.Serving` satisfies it with Bumblebee; the test fake satisfies it
  with canned text, which is how the router is tested without downloading a
  model. Swap the implementation with:

      config :llm_server, serving: MyFakeServing
  """

  @typedoc "Why the serving cannot answer, as reported by `/health`."
  @type reason :: atom() | {atom(), term()}

  @typedoc "A finished generation: the text and how many tokens it took."
  @type completion :: %{text: String.t(), completion_tokens: non_neg_integer()}

  @typedoc """
  Whether the model is loaded, and why not when it is not. Shaped like
  `Llm.LlamaServer.status/0` so the editor's settings menu can render it.
  """
  @type status :: %{
          required(:ready?) => boolean(),
          required(:model_id) => String.t(),
          optional(:loading?) => boolean(),
          optional(:error) => reason() | nil,
          optional(atom()) => term()
        }

  @doc "Generates a full completion for a rendered prompt."
  @callback run(prompt :: String.t(), opts :: keyword()) ::
              {:ok, completion()} | {:error, reason()}

  @doc """
  Generates a completion as a stream of text chunks.

  The stream is consumed in the calling process, so the router can write each
  chunk to the socket as it arrives.
  """
  @callback stream(prompt :: String.t(), opts :: keyword()) ::
              {:ok, Enumerable.t()} | {:error, reason()}

  @doc "Exact token count for text, from the model's own tokenizer."
  @callback token_count(text :: String.t()) :: {:ok, non_neg_integer()} | {:error, reason()}

  @doc """
  Whether the model is loaded, and why not when it is not.

  Mirrors `Llm.LlamaServer.status/0`: a missing model is a status, never a
  crash.
  """
  @callback status() :: status()
end
