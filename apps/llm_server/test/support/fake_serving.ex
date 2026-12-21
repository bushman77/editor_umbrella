defmodule LlmServer.FakeServing do
  @moduledoc """
  A `LlmServer.ServingBehaviour` that answers from a script instead of a
  model, so the router can be tested without downloading weights.

  Scripted per test with `script/1`; the script is held in the calling
  process, which keeps tests async-safe.

      LlmServer.FakeServing.script(text: "hello", completion_tokens: 2)
  """

  @behaviour LlmServer.ServingBehaviour

  @key :llm_server_fake_serving

  @defaults %{
    text: "",
    completion_tokens: 0,
    chunks: nil,
    token_count: {:ok, 1},
    status: %{ready?: true, loading?: false, error: nil},
    result: :ok
  }

  @doc """
  Sets this process's script.

    * `:text` - the full generated text
    * `:chunks` - stream chunks (defaults to one chunk holding `:text`)
    * `:completion_tokens` - reported completion tokens
    * `:token_count` - what `token_count/1` returns, e.g. `{:ok, 9_000}`
    * `:status` - fields merged into the status map
    * `:result` - `:ok`, `{:error, reason}` to fail generation, or
      `{:raise, message}` to blow up the way a real serving can
  """
  @spec script(keyword()) :: :ok
  def script(opts \\ []) do
    script = Map.merge(@defaults, Map.new(opts))
    Process.put(@key, %{script | status: Map.merge(@defaults.status, script.status)})

    :ok
  end

  defp current_script, do: Process.get(@key, @defaults)

  @impl true
  def status, do: Map.put(current_script().status, :model_id, "fake/qwen3-4b")

  @impl true
  def token_count(_text), do: current_script().token_count

  @impl true
  def run(_prompt, _opts) do
    case current_script() do
      %{result: {:raise, message}} ->
        raise message

      %{result: {:error, reason}} ->
        {:error, reason}

      %{text: text, completion_tokens: tokens} ->
        {:ok, %{text: text, completion_tokens: tokens}}
    end
  end

  @impl true
  def stream(_prompt, _opts) do
    case current_script() do
      %{result: {:raise, message}} -> raise message
      %{result: {:error, reason}} -> {:error, reason}
      %{chunks: chunks} when is_list(chunks) -> {:ok, chunks}
      %{text: text} -> {:ok, [text]}
    end
  end
end
