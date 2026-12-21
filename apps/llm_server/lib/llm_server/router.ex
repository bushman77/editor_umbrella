defmodule LlmServer.Router do
  @moduledoc """
  The OpenAI-compatible HTTP surface, served by Bandit on `127.0.0.1:8000`.

  The editor's `Llm.Client` posts to `/v1/chat/completions` and expects
  llama-server's response shape, so that is what this returns, down to the
  error bodies: a prompt that does not fit is an
  `exceed_context_size_error`, which `Llm.Client` maps to
  `{:error, {:context_overflow, message}}`.

  Endpoints:

    * `POST /v1/chat/completions` - streaming and non-streaming
    * `POST /tokenize` - exact token counts for `Llm.TokenCount`
    * `GET /v1/models` - the one loaded model
    * `GET /health` - 200 when the model is loaded, 503 with a reason otherwise

  `/tokenize` is not in llama.cpp's OpenAI surface, but `Llm.TokenCount`
  posts there for exact counts and silently falls back to estimates when it
  is missing. Serving it keeps `Llm.Budget`'s measurements exact under this
  backend too.

  Inference is dispatched through `LlmServer.Config.serving_module/0` so
  tests can stub it (see `LlmServer.ServingBehaviour`).
  """

  use Plug.Router
  use Plug.ErrorHandler

  require Logger

  alias LlmServer.ChatTemplate
  alias LlmServer.Completion
  alias LlmServer.Config
  alias LlmServer.ToolCalls

  plug(:match)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    # Grounded context packs run to tens of thousands of characters.
    length: 32_000_000
  )

  plug(:dispatch)

  # ---------------------------------------------------------------------------
  # Chat completions
  # ---------------------------------------------------------------------------

  post "/v1/chat/completions" do
    case build_request(conn.body_params) do
      {:ok, request} -> complete(conn, request)
      {:error, type, message} -> send_error(conn, 400, type, message)
    end
  end

  # ---------------------------------------------------------------------------
  # Models, tokenize, health
  # ---------------------------------------------------------------------------

  get "/v1/models" do
    status = serving().status()

    send_json(
      conn,
      200,
      Completion.models(status.model_id,
        meta: %{
          "ready" => status.ready?,
          "sequence_length" => Map.get(status, :sequence_length),
          "max_new_tokens" => Map.get(status, :max_new_tokens)
        }
      )
    )
  end

  post "/tokenize" do
    case conn.body_params do
      %{"content" => content} when is_binary(content) ->
        case serving().token_count(content) do
          {:ok, count} ->
            # llama-server returns the ids themselves. `Llm.TokenCount` only
            # reads the length, so the ids here are placeholders and `count`
            # carries the real answer.
            send_json(conn, 200, %{"tokens" => List.duplicate(0, count), "count" => count})

          {:error, reason} ->
            send_error(conn, 503, "model_not_ready", describe(reason))
        end

      _other ->
        send_error(conn, 400, "invalid_request_error", ~s(expected a "content" string))
    end
  end

  get "/health" do
    case serving().status() do
      %{ready?: true} = status ->
        send_json(conn, 200, %{"status" => "ok", "model" => status.model_id})

      %{loading?: true} = status ->
        send_json(conn, 503, %{
          "status" => "loading model",
          "model" => status.model_id,
          "error" => nil
        })

      status ->
        send_json(conn, 503, %{
          "status" => "error",
          "model" => status.model_id,
          "error" => describe(Map.get(status, :error))
        })
    end
  end

  match _ do
    send_error(conn, 404, "not_found", "No route for #{conn.method} #{conn.request_path}")
  end

  # Without this, anything raised below (Bumblebee, Nx, a shape mismatch) left
  # Bandit to send a bare 500 with an empty body, and `Llm.Client` surfaced
  # `{:http_error, 500, ""}` to the editor with nothing to debug from. Now the
  # reason reaches both the log and the response.
  @impl Plug.ErrorHandler
  @spec handle_errors(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def handle_errors(conn, %{kind: kind, reason: reason, stack: stack}) do
    Logger.error(
      "LlmServer.Router #{conn.method} #{conn.request_path} crashed: " <>
        Exception.format(kind, reason, stack)
    )

    send_error(conn, conn.status || 500, "internal_error", describe_crash(kind, reason))
  end

  defp describe_crash(:error, %{__exception__: true} = exception) do
    Exception.message(exception)
  end

  defp describe_crash(kind, reason), do: "#{kind}: #{inspect(reason)}"

  # ---------------------------------------------------------------------------
  # Request building
  # ---------------------------------------------------------------------------

  @typep request :: %{
           prompt: String.t(),
           prompt_tokens: non_neg_integer(),
           opts: keyword(),
           stream?: boolean(),
           model: String.t()
         }

  @spec build_request(map()) :: {:ok, request()} | {:error, String.t(), String.t()}
  defp build_request(%{"messages" => messages} = body) when is_list(messages) do
    with :ok <- reject_images(messages) do
      tools = body |> Map.get("tools") |> List.wrap()

      prompt =
        ChatTemplate.render(messages,
          tools: tools,
          thinking: thinking?(body)
        )

      case check_length(prompt) do
        {:ok, prompt_tokens} ->
          {:ok,
           %{
             prompt: prompt,
             prompt_tokens: prompt_tokens,
             opts: generation_opts(body),
             stream?: body["stream"] == true,
             model: Map.get(body, "model") || Config.model_id()
           }}

        {:error, type, message} ->
          {:error, type, message}
      end
    end
  end

  defp build_request(_body) do
    {:error, "invalid_request_error", ~s(expected a "messages" array)}
  end

  # This backend is text-only: Bumblebee's Qwen3 serving has no projector.
  # Saying so is better than silently answering about an image it never saw.
  defp reject_images(messages) do
    if Enum.any?(messages, &image_part?/1) do
      {:error, "invalid_request_error",
       "This backend is text-only. Image content is not supported by the Axon/Bumblebee " <>
         "serving; use LLM_BACKEND=llamacpp with a profile that has an mmproj."}
    else
      :ok
    end
  end

  defp image_part?(%{"content" => parts}) when is_list(parts) do
    Enum.any?(parts, &(is_map(&1) and Map.get(&1, "type") == "image_url"))
  end

  defp image_part?(_message), do: false

  # llama.cpp takes the switch as `chat_template_kwargs: {"enable_thinking":
  # false}`; the same key is honoured here so a profile's extra_args
  # translate directly. Config sets the default.
  defp thinking?(body) do
    case get_in(body, ["chat_template_kwargs", "enable_thinking"]) do
      value when is_boolean(value) -> value
      _unset -> Config.thinking?()
    end
  end

  defp generation_opts(body) do
    [
      max_new_tokens: positive_integer(body["max_tokens"]) || Config.max_new_tokens(),
      stop: body |> Map.get("stop") |> List.wrap() |> Enum.filter(&is_binary/1)
    ] ++ sampling_opts(body)
  end

  # Passed through so the serving can report that it ignores them, rather
  # than pretending they were applied.
  defp sampling_opts(body) do
    [{:temperature, "temperature"}, {:top_p, "top_p"}, {:top_k, "top_k"}]
    |> Enum.flat_map(fn {key, field} ->
      case Map.get(body, field) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  defp positive_integer(value) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value), do: nil

  # A prompt over the compiled sequence length cannot be served at all, so it
  # is refused in llama-server's own words. Without a tokenizer (model still
  # loading) the check is skipped and the request fails later with a clearer
  # "not ready".
  defp check_length(prompt) do
    limit = Config.sequence_length()

    case serving().token_count(prompt) do
      {:ok, tokens} when tokens >= limit ->
        {:error, "exceed_context_size_error",
         "The prompt is #{tokens} tokens, which exceeds the compiled context size of " <>
           "#{limit}. EXLA needs a static shape, so this limit cannot grow at runtime: " <>
           "ask a narrower question, or raise :sequence_length and restart."}

      {:ok, tokens} ->
        {:ok, tokens}

      {:error, _reason} ->
        {:ok, 0}
    end
  end

  # ---------------------------------------------------------------------------
  # Responses
  # ---------------------------------------------------------------------------

  defp complete(conn, %{stream?: false} = request) do
    case serving().run(request.prompt, request.opts) do
      {:ok, %{text: text, completion_tokens: completion_tokens}} ->
        {content, tool_calls} = ToolCalls.extract(text)

        body =
          Completion.chat_completion(
            id: Completion.new_id(),
            model: request.model,
            content: content,
            tool_calls: tool_calls,
            finish_reason: finish_reason(completion_tokens, request, tool_calls),
            prompt_tokens: request.prompt_tokens,
            completion_tokens: completion_tokens
          )

        send_json(conn, 200, body)

      {:error, reason} ->
        send_error(conn, 503, "model_not_ready", describe(reason))
    end
  end

  defp complete(conn, %{stream?: true} = request) do
    case serving().stream(request.prompt, request.opts) do
      {:ok, stream} ->
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        |> send_chunked(200)
        |> stream_completion(stream, request)

      {:error, reason} ->
        send_error(conn, 503, "model_not_ready", describe(reason))
    end
  end

  # Tool calls are collected from the whole text and sent as one message
  # chunk before the final chunk: the editor only uses `stream: false`, so
  # per-delta tool-call assembly buys nothing in v1.
  defp stream_completion(conn, stream, request) do
    base = [id: Completion.new_id(), model: request.model, created: System.system_time(:second)]

    conn
    |> send_frame(Completion.chunk(base ++ [delta: %{"role" => "assistant"}]))
    |> stream_deltas(stream, base)
    |> case do
      {:error, conn} ->
        conn

      {:ok, conn, text} ->
        {_content, tool_calls} = ToolCalls.extract(text)
        finish = if tool_calls == [], do: "stop", else: "tool_calls"

        {:ok, conn}
        |> send_tool_calls(base, tool_calls)
        |> send_frame(Completion.chunk(base ++ [delta: %{}, finish_reason: finish]))
        |> send_frame(Completion.sse_frame(:done))
        |> unwrap()
    end
  end

  defp stream_deltas({:error, conn}, _stream, _base), do: {:error, conn}

  defp stream_deltas({:ok, conn}, stream, base) do
    stream
    |> Enum.reduce_while({:ok, conn, []}, fn chunk, {:ok, conn, acc} ->
      case send_frame(conn, Completion.chunk(base ++ [delta: %{"content" => chunk}])) do
        {:ok, conn} -> {:cont, {:ok, conn, [chunk | acc]}}
        {:error, conn} -> {:halt, {:error, conn}}
      end
    end)
    |> case do
      {:ok, conn, acc} -> {:ok, conn, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, conn} -> {:error, conn}
    end
  end

  defp send_tool_calls(result, _base, []), do: result

  defp send_tool_calls(result, base, tool_calls) do
    send_frame(result, Completion.chunk(base ++ [delta: %{"tool_calls" => tool_calls}]))
  end

  defp send_frame({:ok, conn}, payload), do: send_frame(conn, payload)
  defp send_frame({:error, conn}, _payload), do: {:error, conn}

  defp send_frame(conn, payload) when is_map(payload) do
    send_frame(conn, Completion.sse_frame(payload))
  end

  # The editor can disconnect mid-answer; that is not an error worth raising.
  defp send_frame(conn, frame) when is_binary(frame) do
    case chunk(conn, frame) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, reason} ->
        Logger.debug("LlmServer.Router stopped streaming: #{inspect(reason)}")
        {:error, conn}
    end
  end

  defp unwrap({:ok, conn}), do: conn
  defp unwrap({:error, conn}), do: conn

  defp finish_reason(completion_tokens, request, tool_calls) do
    cond do
      tool_calls != [] -> "tool_calls"
      completion_tokens >= Keyword.fetch!(request.opts, :max_new_tokens) -> "length"
      true -> "stop"
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp send_error(conn, status, type, message) do
    send_json(conn, status, Completion.error(type, message))
  end

  defp serving, do: Config.serving_module()

  defp describe(nil), do: "The model is not loaded."
  defp describe(:model_loading), do: "The model is still loading."
  defp describe(:not_started), do: "The serving process is not running."

  defp describe(:bumblebee_not_available) do
    "Bumblebee is not installed. Run mix deps.get and recompile."
  end

  defp describe({:model_not_found, path}), do: "Model not found at #{path}"

  # The one failure a user can actually act on, and the lever is not the one
  # most people reach for first.
  defp describe({:out_of_memory, message}) do
    "The compiled computation does not fit the GPU. On this backend memory is " <>
      "dominated by :sequence_length rather than by model size -- Qwen3-0.6B needs " <>
      "about 3.3 GiB at 4096 and about 8 GiB at 8192 -- so lowering :sequence_length " <>
      "in config :llm_server buys far more than a smaller model does. " <>
      "See apps/llm_server/README.md. Underlying error: #{message}"
  end

  defp describe({:generation_failed, message}), do: "Generation failed: #{message}"

  defp describe({:exla_unavailable, reason}) do
    "EXLA could not start, so there is no compiler to generate with. Its NIF needs " <>
      "CUDA 12.9-era libraries, cuDNN 9, NCCL 2 and NVSHMEM 3 on the library path; see " <>
      "apps/llm_server/README.md. Underlying error: #{inspect(reason)}"
  end

  defp describe(reason), do: inspect(reason)
end
