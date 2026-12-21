defmodule LlmServer.RouterTest do
  # Async-safe: the fake serving's script lives in the test process, and the
  # router runs in that same process under Plug.Test.
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias LlmServer.FakeServing

  @opts LlmServer.Router.init([])

  setup do
    FakeServing.script()
    :ok
  end

  defp post(path, body) do
    :post
    |> conn(path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> LlmServer.Router.call(@opts)
  end

  defp get_path(path) do
    :get |> conn(path) |> LlmServer.Router.call(@opts)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp chat(messages, extra \\ %{}) do
    post("/v1/chat/completions", Map.merge(%{"messages" => messages}, extra))
  end

  defp user(content), do: [%{"role" => "user", "content" => content}]

  describe "POST /v1/chat/completions, non-streaming" do
    test "answers in llama-server's response shape" do
      FakeServing.script(text: "The module parses tokens.", completion_tokens: 5)

      conn = chat(user("Explain this module."))
      body = json(conn)

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
      assert body["object"] == "chat.completion"
      assert [choice] = body["choices"]
      assert choice["index"] == 0
      assert choice["finish_reason"] == "stop"
      assert choice["message"]["role"] == "assistant"
      assert choice["message"]["content"] == "The module parses tokens."
      refute Map.has_key?(choice["message"], "tool_calls")
    end

    test "Llm.Client's parser accepts the body" do
      FakeServing.script(text: "An answer.", completion_tokens: 3)

      body = user("Hi") |> chat() |> json()

      assert %{"choices" => [%{"message" => %{"content" => content}, "finish_reason" => reason}]} =
               body

      assert content == "An answer."
      assert reason == "stop"
    end

    test "reports real token counts in usage" do
      FakeServing.script(text: "ok", completion_tokens: 7, token_count: {:ok, 142})

      assert %{"usage" => usage} = user("Hi") |> chat() |> json()

      assert usage == %{
               "prompt_tokens" => 142,
               "completion_tokens" => 7,
               "total_tokens" => 149
             }
    end

    test "a tool call becomes structured tool_calls and leaves content clean" do
      FakeServing.script(
        text:
          ~s(Reading it.\n<tool_call>\n{"name": "editor_read_file", "arguments": {"path": "mix.exs"}}\n</tool_call>),
        completion_tokens: 20
      )

      assert %{"choices" => [choice]} = user("Read mix.exs") |> chat() |> json()

      assert choice["finish_reason"] == "tool_calls"
      assert choice["message"]["content"] == "Reading it."
      assert [call] = choice["message"]["tool_calls"]
      assert call["type"] == "function"
      assert call["function"]["name"] == "editor_read_file"
      assert Jason.decode!(call["function"]["arguments"]) == %{"path" => "mix.exs"}
    end

    test "a malformed tool call stays in content for Llm.ModelOutput" do
      text = ~s(<tool_call>{"name": oops}</tool_call>)
      FakeServing.script(text: text, completion_tokens: 9)

      assert %{"choices" => [choice]} = user("go") |> chat() |> json()

      assert choice["message"]["content"] == text
      refute Map.has_key?(choice["message"], "tool_calls")
      assert choice["finish_reason"] == "stop"
    end

    test "hitting the output limit is reported as finish_reason length" do
      FakeServing.script(text: "truncated", completion_tokens: 16)

      assert %{"choices" => [%{"finish_reason" => "length"}]} =
               user("go") |> chat(%{"max_tokens" => 16}) |> json()
    end

    test "tools are rendered into the prompt rather than rejected" do
      FakeServing.script(text: "ok", completion_tokens: 1)

      tools = [
        %{
          "type" => "function",
          "function" => %{"name" => "editor_read_file", "parameters" => %{"type" => "object"}}
        }
      ]

      conn = chat(user("Read it"), %{"tools" => tools, "tool_choice" => "auto"})

      assert conn.status == 200
    end
  end

  describe "POST /v1/chat/completions, errors" do
    test "a missing messages array is a 400" do
      conn = post("/v1/chat/completions", %{"model" => "x"})

      assert conn.status == 400
      assert json(conn)["error"]["type"] == "invalid_request_error"
    end

    test "a prompt over the compiled window is a context-overflow 400" do
      FakeServing.script(token_count: {:ok, 1_000_000})

      conn = chat(user("a very long prompt"))

      assert conn.status == 400
      assert json(conn)["error"]["type"] == "exceed_context_size_error"
      assert json(conn)["error"]["message"] =~ "static shape"
    end

    test "image content is refused with a clear reason" do
      messages = [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "what is this"},
            %{"type" => "image_url", "image_url" => %{"url" => "data:image/png;base64,AAAA"}}
          ]
        }
      ]

      conn = chat(messages)

      assert conn.status == 400
      assert json(conn)["error"]["message"] =~ "text-only"
    end

    test "a serving that is not ready is a 503" do
      FakeServing.script(result: {:error, :model_loading})

      conn = chat(user("hi"))

      assert conn.status == 503
      assert json(conn)["error"]["type"] == "model_not_ready"
      assert json(conn)["error"]["message"] =~ "still loading"
    end

    test "a crash in the serving reaches the error handler" do
      FakeServing.script(result: {:raise, "something went wrong inside Nx"})

      # Plug.ErrorHandler answers the client and then re-raises, so the crash
      # still reaches the logger and the supervisor.
      assert_raise Plug.Conn.WrapperError, ~r/something went wrong inside Nx/, fn ->
        chat(user("hi"))
      end
    end

    test "the error handler answers with a readable body, not an empty 500" do
      conn =
        LlmServer.Router.handle_errors(conn(:post, "/v1/chat/completions"), %{
          kind: :error,
          reason: %RuntimeError{message: "something went wrong inside Nx"},
          stack: []
        })

      assert conn.status == 500
      assert json(conn)["error"]["type"] == "internal_error"
      assert json(conn)["error"]["message"] =~ "something went wrong inside Nx"
    end

    test "an out-of-memory generation names the sequence length as the lever" do
      FakeServing.script(
        result: {:error, {:out_of_memory, "Out of memory while trying to allocate 8.01GiB."}}
      )

      conn = chat(user("hi"))

      assert conn.status == 503
      assert json(conn)["error"]["message"] =~ ":sequence_length"
      assert json(conn)["error"]["message"] =~ "8.01GiB"
    end

    test "an unknown path is a 404" do
      conn = get_path("/nope")

      assert conn.status == 404
      assert json(conn)["error"]["type"] == "not_found"
    end
  end

  describe "POST /v1/chat/completions, streaming" do
    test "frames the answer as server-sent events" do
      FakeServing.script(chunks: ["Hello", " ", "world"], completion_tokens: 3)

      conn = chat(user("hi"), %{"stream" => true})

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["text/event-stream; charset=utf-8"]
      assert get_resp_header(conn, "cache-control") == ["no-cache"]

      frames = frames(conn)

      assert List.last(frames) == "[DONE]"

      assert Enum.all?(
               frames -- ["[DONE]"],
               &(Jason.decode!(&1)["object"] == "chat.completion.chunk")
             )
    end

    test "the first chunk opens the assistant message and the last closes it" do
      FakeServing.script(chunks: ["a", "b"])

      frames = user("hi") |> chat(%{"stream" => true}) |> frames()
      chunks = frames |> Enum.reject(&(&1 == "[DONE]")) |> Enum.map(&Jason.decode!/1)

      assert hd(chunks)["choices"] |> hd() |> get_in(["delta", "role"]) == "assistant"

      last = List.last(chunks)
      assert last["choices"] |> hd() |> Map.get("finish_reason") == "stop"
      assert last["choices"] |> hd() |> Map.get("delta") == %{}
    end

    test "every generated chunk arrives as a content delta, in order" do
      FakeServing.script(chunks: ["Hel", "lo ", "there"])

      deltas =
        user("hi")
        |> chat(%{"stream" => true})
        |> frames()
        |> Enum.reject(&(&1 == "[DONE]"))
        |> Enum.map(&Jason.decode!/1)
        |> Enum.map(&get_in(&1, ["choices", Access.at(0), "delta", "content"]))
        |> Enum.reject(&is_nil/1)

      assert deltas == ["Hel", "lo ", "there"]
    end

    test "tool calls come as one message chunk before the final chunk" do
      FakeServing.script(
        chunks: [~s(<tool_call>{"name": "ping", "arguments": {}}), "</tool_call>"]
      )

      chunks =
        user("hi")
        |> chat(%{"stream" => true})
        |> frames()
        |> Enum.reject(&(&1 == "[DONE]"))
        |> Enum.map(&Jason.decode!/1)

      tool_chunk =
        Enum.find(chunks, &get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]))

      assert [call] = get_in(tool_chunk, ["choices", Access.at(0), "delta", "tool_calls"])
      assert call["function"]["name"] == "ping"
      assert List.last(chunks)["choices"] |> hd() |> Map.get("finish_reason") == "tool_calls"
    end

    test "a serving that is not ready is still a 503, not a stream" do
      FakeServing.script(result: {:error, :not_started})

      conn = chat(user("hi"), %{"stream" => true})

      assert conn.status == 503
      assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    end
  end

  describe "GET /health" do
    test "200 once the model is loaded" do
      FakeServing.script(status: %{ready?: true})

      conn = get_path("/health")

      assert conn.status == 200
      assert json(conn) == %{"status" => "ok", "model" => "fake/qwen3-4b"}
    end

    test "503 with a reason while the model is loading" do
      FakeServing.script(status: %{ready?: false, loading?: true})

      conn = get_path("/health")

      assert conn.status == 503
      assert json(conn)["status"] == "loading model"
      assert json(conn)["error"] == nil
    end

    test "503 naming the failure when the model could not be loaded" do
      FakeServing.script(
        status: %{ready?: false, loading?: false, error: {:model_not_found, "/m"}}
      )

      conn = get_path("/health")

      assert conn.status == 503
      assert json(conn)["status"] == "error"
      assert json(conn)["error"] =~ "/m"
    end
  end

  describe "GET /v1/models and POST /tokenize" do
    test "models lists the one loaded model" do
      conn = get_path("/v1/models")

      assert conn.status == 200
      assert %{"object" => "list", "data" => [model]} = json(conn)
      assert model["id"] == "fake/qwen3-4b"
      assert model["object"] == "model"
    end

    test "tokenize answers with a count Llm.TokenCount can measure" do
      FakeServing.script(token_count: {:ok, 4})

      conn = post("/tokenize", %{"content" => "some text"})

      assert conn.status == 200
      assert %{"tokens" => tokens, "count" => 4} = json(conn)
      assert length(tokens) == 4
    end

    test "tokenize without content is a 400" do
      conn = post("/tokenize", %{"text" => "wrong key"})

      assert conn.status == 400
      assert json(conn)["error"]["type"] == "invalid_request_error"
    end

    test "tokenize before the model is loaded is a 503" do
      FakeServing.script(token_count: {:error, :model_loading})

      conn = post("/tokenize", %{"content" => "some text"})

      assert conn.status == 503
    end
  end

  defp frames(conn) do
    conn.resp_body
    |> String.split("\n\n", trim: true)
    |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
  end
end
