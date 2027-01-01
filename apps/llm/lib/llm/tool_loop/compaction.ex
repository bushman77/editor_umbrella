defmodule Llm.ToolLoop.Compaction do
  @moduledoc """
  Shrinks a tool-loop conversation until the whole request fits the token
  budget. Pure: callers pass the messages, the tool schemas, the budget and a
  token counter.

  A conversation is `[system?, history..., current request, rounds...]`, where
  `:prefix_length` is how many messages came before the first tool round, so
  the current request is the last of them. Steps, cheapest loss first,
  re-measuring after each:

    1. Compact tool results from older rounds, oldest first.
    2. Drop history turns, oldest first, a question with its answer.
    3. Compact the newest round's tool results.

  Never touched: the system message, the current request (with the user's
  question) and the assistant tool-call messages. A compacted tool result
  keeps its `tool_call_id`, so every call keeps its result and no result is
  orphaned. It also keeps its first lines, its size and the tool's name, so
  the model knows what it had and can ask again with a narrower request.
  """

  alias Llm.Budget

  @older_round_keep_chars 600
  @newest_round_keep_chars 2_000
  @older_round_deep_keep_chars 160
  @newest_round_deep_keep_chars 360
  @marker "[compacted to save context:"

  @type report :: %{
          budget: pos_integer(),
          tokens_before: non_neg_integer(),
          tokens_after: non_neg_integer(),
          compacted_results: non_neg_integer(),
          dropped_history: non_neg_integer(),
          prefix_length: non_neg_integer()
        }

  @type opts :: [
          budget: pos_integer(),
          counter: Budget.counter(),
          tools: [map()],
          prefix_length: non_neg_integer()
        ]

  @doc """
  Returns `{:ok, messages, report}` when the request fits `:budget` tokens,
  or `{:over_budget, messages, report}` with everything compactable compacted.
  """
  @spec fit([map()], opts()) :: {:ok | :over_budget, [map()], report()}
  def fit(messages, opts) when is_list(messages) do
    budget = Keyword.fetch!(opts, :budget)
    counter = Keyword.get(opts, :counter, &Budget.estimate_tokens/1)
    tools = Keyword.get(opts, :tools, [])
    prefix_length = Keyword.get(opts, :prefix_length, length(messages))
    measure = &Budget.request_tokens(&1, tools, counter: counter)

    before = measure.(messages)

    report = %{
      budget: budget,
      tokens_before: before,
      tokens_after: before,
      compacted_results: 0,
      dropped_history: 0
    }

    {messages, prefix_length, report} =
      {messages, prefix_length, report}
      |> step(measure, &compact_older_results/2)
      |> step(measure, &drop_history/2)
      |> step(measure, &compact_newest_results/2)
      # Earlier results may already be compacted when a later tool round
      # arrives. Shrink those retained prefixes further before giving up.
      |> step(measure, &deep_compact_older_results/2)
      |> step(measure, &deep_compact_newest_results/2)

    report = Map.put(report, :prefix_length, prefix_length)
    {if(report.tokens_after <= budget, do: :ok, else: :over_budget), messages, report}
  end

  @doc "True when a tool result has already been compacted."
  @spec compacted?(map()) :: boolean()
  def compacted?(message) do
    case content(message) do
      text when is_binary(text) -> String.contains?(text, @marker)
      _other -> false
    end
  end

  # Applies `shrink` one change at a time until the request fits or the step
  # has nothing left to shrink. Dropping history shortens the prefix, so each
  # change returns the new prefix length along with the messages.
  defp step({messages, prefix_length, report}, measure, shrink) do
    if report.tokens_after <= report.budget do
      {messages, prefix_length, report}
    else
      case shrink.(messages, prefix_length) do
        {:changed, messages, prefix_length, kind} ->
          report =
            report
            |> Map.update!(kind, &(&1 + 1))
            |> Map.put(:tokens_after, measure.(messages))

          step({messages, prefix_length, report}, measure, shrink)

        :unchanged ->
          {messages, prefix_length, report}
      end
    end
  end

  # -- step 1: older rounds ----------------------------------------------------

  defp compact_older_results(messages, prefix_length) do
    newest = newest_round_start(messages, prefix_length)

    compact_first(
      messages,
      prefix_length,
      fn message, index -> index >= prefix_length and index < newest and tool?(message) end,
      @older_round_keep_chars
    )
  end

  # -- step 3: newest round ----------------------------------------------------

  defp compact_newest_results(messages, prefix_length) do
    newest = newest_round_start(messages, prefix_length)

    compact_first(
      messages,
      prefix_length,
      fn message, index -> index >= newest and tool?(message) end,
      @newest_round_keep_chars
    )
  end

  defp deep_compact_older_results(messages, prefix_length) do
    newest = newest_round_start(messages, prefix_length)

    compact_first(
      messages,
      prefix_length,
      fn message, index -> index >= prefix_length and index < newest and tool?(message) end,
      @older_round_deep_keep_chars
    )
  end

  defp deep_compact_newest_results(messages, prefix_length) do
    newest = newest_round_start(messages, prefix_length)

    compact_first(
      messages,
      prefix_length,
      fn message, index -> index >= newest and tool?(message) end,
      @newest_round_deep_keep_chars
    )
  end

  defp compact_first(messages, prefix_length, eligible?, keep_chars) do
    messages
    |> Enum.with_index()
    |> Enum.find(fn {message, index} ->
      eligible?.(message, index) and compactable_chars(message) > keep_chars
    end)
    |> case do
      nil ->
        :unchanged

      {message, index} ->
        {:changed, List.replace_at(messages, index, compact(message, keep_chars)), prefix_length,
         :compacted_results}
    end
  end

  defp compactable_chars(message) do
    message
    |> content()
    |> compact_prefix()
    |> String.length()
  end

  defp compact_prefix(text) when is_binary(text) do
    text
    |> String.split(@marker, parts: 2)
    |> hd()
  end

  defp compact(message, keep_chars) do
    text = content(message)
    name = Map.get(message, :name) || Map.get(message, "name") || "tool"
    original_chars = original_chars(text)

    compacted =
      String.slice(compact_prefix(text), 0, keep_chars) <>
        "\n#{@marker} this #{name} result was #{original_chars} characters; only the " <>
        "start is kept.#{resume_hint(text, name)}]"

    put_content(message, compacted)
  end

  defp original_chars(text) do
    case Regex.run(~r/result was (\\d+) characters;/, text, capture: :all_but_first) do
      [digits] ->
        String.to_integer(digits)

      _ ->
        String.length(text)
    end
  end

  # Jason serialises map keys in term order, so the bulk field (`content`,
  # `files`) is written before its cursor (`next_line`, `next_entry`) and the
  # note that explains it. A prefix slice therefore drops exactly the part the
  # model needs to ask for the rest, so carry it past the slice.
  defp resume_hint(text, name) do
    case Jason.decode(text) do
      {:ok, %{"note" => note}} when is_binary(note) ->
        " #{note}"

      {:ok, %{"result" => %{"next_entry" => next}}} when is_integer(next) ->
        " Call #{name} again with start_entry=#{next} for the rest."

      {:ok, %{"result" => %{"next_line" => next}}} when is_integer(next) ->
        " Call #{name} again with start_line=#{next} for the rest."

      _other ->
        preserved_resume_hint(text, name)
    end
  end

  defp preserved_resume_hint(text, name) do
    call = "Call #{name} again with "

    case String.split(text, call, parts: 2) do
      [_before, rest] ->
        hint = rest |> String.split("]", parts: 2) |> hd()
        " #{call}#{hint}"

      _ ->
        " Call the tool again with a narrower request if you need the rest."
    end
  end

  # -- step 2: history ---------------------------------------------------------

  # History sits between the system message and the current request. A turn
  # is a user message plus the assistant answers that follow it, so the
  # history keeps starting with a user message.
  defp drop_history(messages, prefix_length) do
    first = if system?(List.first(messages)), do: 1, else: 0
    last = prefix_length - 2

    if last >= first do
      turn_end =
        messages
        |> Enum.slice((first + 1)..last//1)
        |> Enum.find_index(&(role(&1) == "user"))
        |> case do
          nil -> last
          offset -> first + offset
        end

      count = turn_end - first + 1
      {before, rest} = Enum.split(messages, first)

      {:changed, before ++ Enum.drop(rest, count), prefix_length - count, :dropped_history}
    else
      :unchanged
    end
  end

  defp newest_round_start(messages, prefix_length) do
    messages
    |> Enum.with_index()
    |> Enum.filter(fn {message, index} ->
      index >= prefix_length and assistant_with_calls?(message)
    end)
    |> List.last()
    |> case do
      nil -> length(messages)
      {_message, index} -> index
    end
  end

  # -- helpers -----------------------------------------------------------------

  defp tool?(message), do: role(message) == "tool"
  defp system?(nil), do: false
  defp system?(message), do: role(message) == "system"

  defp assistant_with_calls?(message) do
    role(message) == "assistant" and
      match?([_ | _], Map.get(message, :tool_calls) || Map.get(message, "tool_calls"))
  end

  defp role(message), do: Map.get(message, :role) || Map.get(message, "role")
  defp content(message), do: Map.get(message, :content) || Map.get(message, "content")

  defp put_content(message, text) do
    if Map.has_key?(message, :content),
      do: Map.put(message, :content, text),
      else: Map.put(message, "content", text)
  end
end
