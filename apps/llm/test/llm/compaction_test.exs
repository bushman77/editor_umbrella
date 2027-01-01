defmodule Llm.ToolLoop.CompactionTest do
  use ExUnit.Case, async: true

  alias Llm.ToolLoop.Compaction

  # One token per character keeps the arithmetic readable.
  @counter &String.length/1

  defp system, do: %{role: "system", content: "rules"}
  defp user(text), do: %{role: "user", content: text}
  defp assistant(text), do: %{role: "assistant", content: text}

  defp round(id, result_chars) do
    round_result(id, String.duplicate("a", result_chars))
  end

  defp round_result(id, content) do
    call = %{
      "id" => id,
      "type" => "function",
      "function" => %{"name" => "editor_read_file", "arguments" => "{}"}
    }

    [
      %{"role" => "assistant", "content" => nil, "tool_calls" => [call]},
      %{
        role: "tool",
        tool_call_id: id,
        name: "editor_read_file",
        content: content
      }
    ]
  end

  defp fit(messages, budget, prefix_length) do
    Compaction.fit(messages, budget: budget, counter: @counter, prefix_length: prefix_length)
  end

  test "a request that fits is returned untouched" do
    messages = [system(), user("question")]

    assert {:ok, ^messages, %{compacted_results: 0, dropped_history: 0}} =
             fit(messages, 10_000, 2)
  end

  test "older rounds are compacted before the newest" do
    messages = [system(), user("question")] ++ round("a", 5_000) ++ round("b", 5_000)

    {:ok, result, report} = fit(messages, 7_000, 2)

    [_s, _u, _ca, old_result, _cb, new_result] = result
    assert Compaction.compacted?(old_result)
    refute Compaction.compacted?(new_result)
    assert old_result.tool_call_id == "a"
    assert report.compacted_results == 1
    assert report.tokens_after <= 7_000
  end

  test "history goes before the newest evidence, a question with its answer" do
    history = [
      user("old q1"),
      assistant(String.duplicate("h", 3_000)),
      user("old q2"),
      assistant("a2")
    ]

    messages = [system()] ++ history ++ [user("question")] ++ round("a", 3_000)

    {:ok, result, report} = fit(messages, 3_500, 6)

    assert report.dropped_history == 1
    assert report.prefix_length == 4

    assert Enum.map(result, &(&1[:content] || &1["content"])) |> Enum.take(4) == [
             "rules",
             "old q2",
             "a2",
             "question"
           ]

    refute Compaction.compacted?(List.last(result))
  end

  test "the system message, current request and tool calls are never removed" do
    messages =
      [system(), user(String.duplicate("q", 2_000))] ++ round("a", 9_000) ++ round("b", 9_000)

    {:over_budget, result, report} = fit(messages, 1_000, 2)

    assert length(result) == length(messages)
    assert Enum.at(result, 0) == system()
    assert Enum.at(result, 1) == Enum.at(messages, 1)
    assert Enum.all?(Enum.filter(result, &(&1[:role] == "tool")), &Compaction.compacted?/1)
    assert report.compacted_results == 2
    assert report.tokens_after > 1_000
  end

  test "a compacted result says what it was and keeps its start" do
    messages = [system(), user("q")] ++ round("a", 5_000) ++ round("b", 100)

    {:ok, result, _report} = fit(messages, 1_500, 2)
    compacted = Enum.at(result, 3)

    assert String.starts_with?(compacted.content, String.duplicate("a", 600))
    assert compacted.content =~ "editor_read_file result was 5000 characters"
  end

  test "already compacted results shrink again and preserve read continuation hints" do
    read_result =
      Jason.encode!(%{
        "result" => %{
          "content" => String.duplicate("a", 5_000),
          "next_line" => 184
        }
      })

    original_size = String.length(read_result)

    messages =
      [system(), user("question")] ++
        round_result("a", read_result) ++
        round("b", 5_000)

    {:ok, once_compacted, _first_report} = fit(messages, 8_000, 2)
    old_result = Enum.at(once_compacted, 3)
    assert old_result.content =~ "start_line=184"

    {:ok, deeply_compacted, report} = fit(once_compacted, 1_600, 2)
    old_result = Enum.at(deeply_compacted, 3)

    assert report.compacted_results >= 2
    assert report.tokens_after <= 1_600
    assert String.length(old_result.content) < String.length(Enum.at(once_compacted, 3).content)
    assert old_result.content =~ "editor_read_file result was #{original_size} characters"
    assert old_result.content =~ "start_line=184"
  end
end
