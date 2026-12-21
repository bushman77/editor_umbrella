defmodule LlmServer.ConfigTest do
  # Not async: moves the :llm_server model config around.
  use ExUnit.Case, async: false

  alias LlmServer.Config

  setup do
    saved = Application.fetch_env(:llm_server, :model)

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:llm_server, :model, value)
        :error -> Application.delete_env(:llm_server, :model)
      end
    end)

    :ok
  end

  defp put_model(value), do: Application.put_env(:llm_server, :model, value)

  test "a bare name is a Hugging Face repo id" do
    put_model("Qwen/Qwen3-4B")

    assert Config.model_source() == {:hf, "Qwen/Qwen3-4B"}
    assert Config.model_id() == "Qwen/Qwen3-4B"
  end

  test "a path is a local checkpoint and is expanded" do
    put_model("~/models/qwen3-4b")

    assert Config.model_source() == {:local, Path.expand("~/models/qwen3-4b")}
    assert Config.model_id() == "qwen3-4b"
  end

  test "an explicit tuple is taken as given" do
    put_model({:hf, "Qwen/Qwen3-8B"})

    assert Config.model_source() == {:hf, "Qwen/Qwen3-8B"}
  end

  test "model_id can be set independently of the source" do
    put_model("~/models/qwen3-4b")
    Application.put_env(:llm_server, :model_id, "my-qwen")
    on_exit(fn -> Application.delete_env(:llm_server, :model_id) end)

    assert Config.model_id() == "my-qwen"
  end
end
