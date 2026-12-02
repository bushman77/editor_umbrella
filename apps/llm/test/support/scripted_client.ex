defmodule Llm.Test.ScriptedClient do
  @moduledoc """
  Stands in for `Llm.Client` in `Llm.ToolLoop` tests (`client: Llm.Test.ScriptedClient`).

  Replays scripted completions in order and records every request the loop
  sends. State lives in the calling process: the tool loop runs tools and
  inference in the process that called it.
  """

  @key __MODULE__

  @spec script([{:ok, map()} | {:error, term()}]) :: :ok
  def script(responses) when is_list(responses) do
    Process.put(@key, %{responses: responses, requests: []})
    :ok
  end

  @doc "Requests in the order they were sent: `%{messages: [...], tools: [...], opts: [...]}`."
  @spec requests() :: [map()]
  def requests, do: @key |> Process.get(%{requests: []}) |> Map.get(:requests) |> Enum.reverse()

  @spec chat_completion([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def chat_completion(messages, opts) do
    state = Process.get(@key, %{responses: [], requests: []})
    request = %{messages: messages, tools: Keyword.get(opts, :tools, []), opts: opts}

    {reply, rest} =
      case state.responses do
        [next | rest] -> {next, rest}
        [] -> {answer("No more scripted replies."), []}
      end

    Process.put(@key, %{state | responses: rest, requests: [request | state.requests]})
    reply
  end

  @doc "A completion asking for one tool call, in the shape `Llm.Client` returns."
  @spec tool_call(String.t(), String.t(), map()) :: {:ok, map()}
  def tool_call(id, name, arguments) do
    raw_call = %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => name, "arguments" => Jason.encode!(arguments)}
    }

    {:ok,
     %{
       content: nil,
       finish_reason: "tool_calls",
       tool_calls: [%{id: id, name: name, arguments: arguments, raw: raw_call}],
       message: %{"role" => "assistant", "content" => nil, "tool_calls" => [raw_call]},
       raw: %{}
     }}
  end

  @doc "A final text answer."
  @spec answer(String.t()) :: {:ok, map()}
  def answer(text) do
    {:ok,
     %{
       content: text,
       finish_reason: "stop",
       tool_calls: [],
       message: %{"role" => "assistant", "content" => text},
       raw: %{}
     }}
  end
end
