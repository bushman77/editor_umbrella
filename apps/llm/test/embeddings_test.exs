defmodule Llm.EmbeddingsTest do
  use ExUnit.Case, async: true

  alias Llm.Embeddings.LlamaCpp

  test "batches inputs, validates dimensions, and normalizes vectors" do
    request = fn
      :post, "http://127.0.0.1:8091/v1/embeddings", opts ->
        assert opts[:json].input == ["one", "two"]

        {:ok,
         %Req.Response{
           status: 200,
           body: %{
             "data" => [
               %{"index" => 1, "embedding" => [0, 2]},
               %{"index" => 0, "embedding" => [3, 4]}
             ]
           }
         }}
    end

    assert {:ok, [[first, second], [zero, one]]} =
             LlamaCpp.embed(["one", "two"], request: request, dimensions: 2, attempts: 1)

    assert_in_delta first, 0.6, 1.0e-10
    assert_in_delta second, 0.8, 1.0e-10
    assert zero == 0
    assert one == 1
  end

  test "rejects incompatible and nonfinite dimensions" do
    assert {:error, {:incompatible_dimensions, 1, 2}} =
             LlamaCpp.embed(["x"], dimensions: 2, attempts: 1, request: response([1]))

    assert {:error, :nonfinite_embedding} =
             LlamaCpp.embed(["x"], dimensions: 2, attempts: 1, request: response([1, :bad]))
  end

  test "rejects malformed responses and empty batches" do
    assert {:error, :invalid_embedding_response} =
             LlamaCpp.embed(["x"], dimensions: 2, attempts: 1, request: response(nil))

    assert {:error, :empty_batch} = LlamaCpp.embed([], dimensions: 2)
  end

  test "health verifies server identity and embedding capability" do
    request = fn
      :get, "http://127.0.0.1:8091/health", _ ->
        {:ok, %Req.Response{status: 200, body: %{"status" => "ok"}}}

      :get, "http://127.0.0.1:8091/props", _ ->
        {:ok,
         %Req.Response{
           status: 200,
           body: %{"model_alias" => "code-model", "modalities" => %{"embedding" => true}}
         }}

      :post, _, _ ->
        {:ok,
         %Req.Response{status: 200, body: %{"data" => [%{"index" => 0, "embedding" => [3, 4]}]}}}
    end

    assert {:ok, %{model: "code-model", dimensions: 2, embedding: true}} =
             LlamaCpp.health(request: request, model: "code-model", dimensions: 2, attempts: 1)
  end

  test "health rejects a non matching listener" do
    request = fn
      :get, "http://127.0.0.1:8091/health", _ ->
        {:ok, %Req.Response{status: 200, body: %{}}}

      :get, "http://127.0.0.1:8091/props", _ ->
        {:ok,
         %Req.Response{
           status: 200,
           body: %{"model_alias" => "chat-model", "modalities" => %{"embedding" => false}}
         }}
    end

    assert {:error, :server_not_embedding_capable} =
             LlamaCpp.health(request: request, model: "code-model", dimensions: 2, attempts: 1)
  end

  defp response(vector) do
    fn :post, _, _ ->
      {:ok,
       %Req.Response{status: 200, body: %{"data" => [%{"index" => 0, "embedding" => vector}]}}}
    end
  end
end
