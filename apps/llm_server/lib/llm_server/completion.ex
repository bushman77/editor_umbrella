defmodule LlmServer.Completion do
  @moduledoc """
  Builds the OpenAI-shaped bodies `Llm.Client` parses.

  Pure: every field comes from the arguments, so a response can be asserted
  on without a model. The shapes follow what `llama-server` returns, because
  `Llm.Client.parse_completion_body/1` reads
  `choices[0].message.content`, `choices[0].message.tool_calls` and
  `choices[0].finish_reason`, and logs `usage.prompt_tokens`.

  `tool_calls` is omitted when there are none, the way llama.cpp omits it.
  """

  @doc """
  A `chat.completion` body.

  Required: `:id`, `:model`, `:content`, `:prompt_tokens`,
  `:completion_tokens`. Optional: `:tool_calls` (default `[]`),
  `:finish_reason` (derived when absent), `:created` (default now).
  """
  @spec chat_completion(keyword()) :: map()
  def chat_completion(fields) when is_list(fields) do
    tool_calls = Keyword.get(fields, :tool_calls, [])
    content = Keyword.fetch!(fields, :content)
    prompt_tokens = Keyword.fetch!(fields, :prompt_tokens)
    completion_tokens = Keyword.fetch!(fields, :completion_tokens)

    message =
      %{"role" => "assistant", "content" => content}
      |> put_tool_calls(tool_calls)

    %{
      "id" => Keyword.fetch!(fields, :id),
      "object" => "chat.completion",
      "created" => Keyword.get_lazy(fields, :created, &now/0),
      "model" => Keyword.fetch!(fields, :model),
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => finish_reason(fields, tool_calls)
        }
      ],
      "usage" => %{
        "prompt_tokens" => prompt_tokens,
        "completion_tokens" => completion_tokens,
        "total_tokens" => prompt_tokens + completion_tokens
      }
    }
  end

  @doc """
  One `chat.completion.chunk` for the SSE stream.

  `:delta` is the chunk's delta map; `:finish_reason` is `nil` on every
  chunk but the last.
  """
  @spec chunk(keyword()) :: map()
  def chunk(fields) when is_list(fields) do
    %{
      "id" => Keyword.fetch!(fields, :id),
      "object" => "chat.completion.chunk",
      "created" => Keyword.get_lazy(fields, :created, &now/0),
      "model" => Keyword.fetch!(fields, :model),
      "choices" => [
        %{
          "index" => 0,
          "delta" => Keyword.get(fields, :delta, %{}),
          "finish_reason" => Keyword.get(fields, :finish_reason)
        }
      ]
    }
  end

  @doc """
  One `data:` frame of a `text/event-stream` body, terminator included.

  ## Examples

      iex> LlmServer.Completion.sse_frame(%{"a" => 1})
      ~s(data: {"a":1}\\n\\n)

      iex> LlmServer.Completion.sse_frame(:done)
      "data: [DONE]\\n\\n"
  """
  @spec sse_frame(map() | :done) :: String.t()
  def sse_frame(:done), do: "data: [DONE]\n\n"
  def sse_frame(payload) when is_map(payload), do: "data: " <> Jason.encode!(payload) <> "\n\n"

  @doc "The `/v1/models` body for the one loaded model."
  @spec models(String.t(), keyword()) :: map()
  def models(model_id, fields \\ []) when is_binary(model_id) do
    %{
      "object" => "list",
      "data" => [
        %{
          "id" => model_id,
          "object" => "model",
          "created" => Keyword.get_lazy(fields, :created, &now/0),
          "owned_by" => "llm_server"
        }
        |> maybe_put("meta", Keyword.get(fields, :meta))
      ]
    }
  end

  @doc """
  An error body in llama-server's shape.

  `:exceed_context_size_error` is the type `Llm.Client` turns into
  `{:error, {:context_overflow, message}}`, so a prompt that does not fit the
  compiled sequence length is reported the same way llama.cpp reports one
  that does not fit `--ctx-size`.
  """
  @spec error(String.t(), String.t()) :: map()
  def error(type, message) when is_binary(type) and is_binary(message) do
    %{"error" => %{"type" => type, "message" => message, "code" => type}}
  end

  @doc """
  A unique completion id. Mirrors OpenAI's `chatcmpl-` prefix so anything
  matching on it keeps working.
  """
  @spec new_id() :: String.t()
  def new_id, do: "chatcmpl-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp put_tool_calls(message, []), do: message
  defp put_tool_calls(message, tool_calls), do: Map.put(message, "tool_calls", tool_calls)

  defp finish_reason(fields, tool_calls) do
    case Keyword.get(fields, :finish_reason) do
      nil -> if tool_calls == [], do: "stop", else: "tool_calls"
      reason -> reason
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp now, do: System.system_time(:second)
end
