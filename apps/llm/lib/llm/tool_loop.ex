defmodule Llm.ToolLoop do
  @moduledoc """
  Runs a bounded local tool-call loop.

  Flow:

    1. Send messages + tool definitions to the model.
    2. If the model returns final content, return it.
    3. If the model returns tool calls, execute only whitelisted tools.
    4. Append assistant tool-call message and tool result messages.
    5. Send the updated conversation back to the model.
    6. Repeat until final content or max tool rounds is reached.

  Before every inference the whole request is measured against the model's
  context budget (`Llm.Budget.context_budget/1`) and, when it would not fit,
  shrunk by `Llm.ToolLoop.Compaction`. If even that cannot make room, the loop
  stops using tools and answers from what it already has.

  Options beyond `Llm.Client`'s: `:max_tool_rounds`, `:workspace_root`,
  `:client` (a module with `chat_completion/2`, for tests) and
  `:token_counter` (default `Llm.TokenCount.count/1`).
  """

  require Logger

  alias Llm.Investigation
  alias Llm.ToolLoop.Compaction

  @default_max_tokens 1_024

  @type message :: map()
  @type run_result ::
          {:ok, String.t()}
          | {:ok, map()}
          | {:error, term()}

  @spec run([message()], keyword()) :: run_result()
  def run(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    max_rounds = Keyword.get(opts, :max_tool_rounds, Llm.Settings.max_tool_rounds())

    opts =
      opts
      |> Keyword.put_new(:tools, Llm.ToolRouter.tools())
      |> Keyword.put_new(:tool_choice, "auto")
      |> Keyword.put_new(:max_tokens, Llm.Venice.setting(:max_tokens, @default_max_tokens))
      |> Keyword.put_new(:stop, Llm.ModelOutput.loop_stop_sequences())
      |> put_llm_chat_defaults()
      |> Keyword.put(:prefix_length, length(messages))

    Llm.ToolRouter.with_workspace_root(Keyword.get(opts, :workspace_root), fn ->
      # Recalled lines must pass through the same scoped router as live reads.
      Llm.VeniceRun.track(fn ->
        do_run(messages, Investigation.start(opts), 0, max_rounds)
      end)
    end)
  end

  defp put_llm_chat_defaults(opts) do
    Enum.reduce(Llm.Sampling.keys(), opts, fn key, acc ->
      case Llm.Sampling.value(key) do
        nil -> acc
        value -> Keyword.put_new(acc, key, value)
      end
    end)
  end

  @spec run_text(String.t(), keyword()) :: run_result()
  def run_text(prompt, opts \\ []) when is_binary(prompt) and is_list(opts) do
    run([%{role: "user", content: prompt}], opts)
  end

  defp do_run(messages, opts, round, max_rounds) when round >= max_rounds do
    Logger.warning("Max tool rounds reached; forcing final no-tool answer")
    finalize_from_context(messages, opts, max_rounds)
  end

  defp do_run(messages, opts, round, max_rounds) do
    case fit_budget(Investigation.guide(messages, opts), opts, Keyword.get(opts, :tools, [])) do
      {:ok, messages, opts} ->
        infer(messages, opts, round, max_rounds)

      {:over_budget, messages, opts} ->
        Logger.warning("Context full after compaction; answering without more tools")
        finalize_from_context(unguided(messages, opts), opts, :context_full)
    end
  end

  defp infer(messages, opts, round, max_rounds) do
    Logger.debug(
      "ToolLoop round=#{round}/#{max_rounds} " <>
        "tool_choice=#{inspect(Keyword.get(opts, :tool_choice))} " <>
        "tools=#{length(Keyword.get(opts, :tools, []))} " <>
        "messages=#{length(messages)}"
    )

    response = client(opts).chat_completion(messages, opts)
    messages = unguided(messages, opts)

    case response do
      {:ok, %{tool_calls: [_ | _] = tool_calls} = completion} ->
        log_usage(completion, round)

        model =
          if Llm.backend() == :venice,
            do: "Venice/#{Application.get_env(:llm, :venice_model)}",
            else: Llm.Profiles.current()

        Logger.debug("#{model} requested #{length(tool_calls)} tool call(s)")

        with {:ok, next_messages, opts} <-
               append_tool_results(messages, completion, tool_calls, opts) do
          continue(next_messages, opts_after_tool_round(opts), round + 1, max_rounds)
        end

      {:ok, %{content: content} = completion} when is_binary(content) ->
        log_usage(completion, round)
        handle_text_completion(messages, completion, content, opts, round, max_rounds)

      {:ok, completion} ->
        {:ok, completion}

      {:error, {:reasoning_only, "length"}} = error ->
        case {Llm.backend(), opts[:ledger]} do
          {:venice, %{} = ledger} ->
            if System.get_env("VENICE_RECOVER_LENGTH") == "1" and Llm.VeniceRun.allow() == :ok do
              case finalize_from_context(messages, opts, :output_limit) do
                {:ok, text} when is_binary(text) -> {:ok, text}
                _ -> partial_report(ledger, :output_limit)
              end
            else
              partial_report(ledger, :output_limit)
            end

          _ ->
            error
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Measures the whole request and compacts it when needed. Dropped history
  # shortens the prefix, so the new length travels on in `opts`.
  defp fit_budget(messages, opts, tools) do
    budget = Llm.Budget.context_budget(max_tokens: Keyword.get(opts, :max_tokens))

    {status, messages, report} =
      Compaction.fit(messages,
        budget: budget,
        counter: Keyword.get(opts, :token_counter, &Llm.TokenCount.count/1),
        tools: tools,
        prefix_length: Keyword.get(opts, :prefix_length, length(messages))
      )

    if report.compacted_results + report.dropped_history > 0 do
      Llm.VeniceRun.compacted()

      Logger.info(
        "Compacted request from ~#{report.tokens_before} to ~#{report.tokens_after} tokens " <>
          "(budget #{budget}): #{report.compacted_results} tool result(s) shortened, " <>
          "#{report.dropped_history} history turn(s) dropped"
      )
    end

    {status, messages, Keyword.put(opts, :prefix_length, report.prefix_length)}
  end

  # llama-server reports the prompt tokens it actually processed; logging it
  # beside our estimate shows how far the estimate is from the truth.
  defp log_usage(%{raw: %{"usage" => %{"prompt_tokens" => prompt_tokens}}}, round)
       when is_integer(prompt_tokens) do
    Logger.info("ToolLoop round #{round}: server counted #{prompt_tokens} prompt tokens")
  end

  defp log_usage(_completion, _round), do: :ok

  defp client(opts), do: Keyword.get(opts, :client, Llm.Client)

  # The server returned text. It may be a final answer, or a tool call that
  # llama.cpp failed to parse (more common with low-bit quants).
  defp handle_text_completion(messages, completion, content, opts, round, max_rounds) do
    with true <- Llm.ModelOutput.tool_call_text?(content),
         {:ok, tool_calls} <- Llm.ModelOutput.parse_tool_calls(content) do
      Logger.warning("Model wrote #{length(tool_calls)} tool call(s) as text; executing them")

      text_completion = %{completion | message: nil, tool_calls: tool_calls}

      with {:ok, next_messages, opts} <-
             append_tool_results(messages, text_completion, tool_calls, opts) do
        continue(next_messages, opts_after_tool_round(opts), round + 1, max_rounds)
      end
    else
      _not_a_tool_call -> Investigation.audit(final_answer(completion, content), opts)
    end
  end

  defp unguided(messages, opts) do
    if opts[:ledger], do: Enum.drop(messages, -1), else: messages
  end

  defp continue(messages, opts, round, max_rounds) do
    case opts[:ledger] && Investigation.stop(opts[:ledger]) do
      nil -> do_run(messages, opts, round, max_rounds)
      reason -> finalize_from_context(messages, opts, reason)
    end
  end

  defp final_answer(completion, content) do
    visible =
      content
      |> Llm.ModelOutput.strip_reasoning()
      |> Llm.ModelOutput.collapse_repetition()

    case visible do
      "" -> {:ok, completion}
      visible -> {:ok, visible}
    end
  end

  defp append_tool_results(messages, completion, tool_calls, opts) do
    with :ok <- Llm.VeniceRun.allow() do
      execute_tool_results(messages, completion, tool_calls, opts)
    end
  end

  defp execute_tool_results(messages, completion, tool_calls, opts) do
    assistant_message = assistant_message_for_completion(completion)

    limit =
      Llm.Budget.tool_result_char_limit(
        max_tokens: Keyword.get(opts, :max_tokens),
        tools: Keyword.get(opts, :tools, [])
      )

    limit =
      if opts[:ledger] do
        # Share a bounded allowance across a batch. Preserve cursors via Page.
        chars =
          cond do
            opts[:ledger][:v6] -> 14_000
            opts[:ledger].stale > 0 -> 16_000
            true -> 40_000
          end

        min(limit, max(2_000, div(chars, max(length(tool_calls), 1))))
      else
        limit
      end

    execute = fn call -> Investigation.execute(call, opts, &execute_tool_call/1) end

    encode = fn result, call ->
      result
      |> annotate_tool_result(call.name)
      |> tool_result_message(call, limit)
    end

    tool_messages =
      if opts[:ledger][:v6] do
        results = Llm.Review.batch(tool_calls, execute)

        Enum.zip_with(results, tool_calls, fn result, call ->
          encode.(Llm.Review.compact(result, call, opts[:ledger]), call)
        end)
      else
        Enum.map(tool_calls, fn call -> encode.(execute.(call), call) end)
      end

    batch = [assistant_message | tool_messages]

    if ledger = opts[:ledger] do
      next = Investigation.advance(ledger, tool_calls, batch)
      prefix = Enum.take(messages, opts[:prefix_length])
      {:ok, prefix ++ Enum.concat(next.recent), Keyword.put(opts, :ledger, next)}
    else
      {:ok, messages ++ batch, opts}
    end
  rescue
    error -> {:error, error}
  end

  # Reasoning is never replayed: it burns context and the template re-adds
  # nothing useful from it on the next turn.
  defp assistant_message_for_completion(%{message: message}) when is_map(message) do
    message
    |> Map.drop(["reasoning_content", :reasoning_content])
    |> Map.update("content", nil, &strip_replayed_content/1)
  end

  defp assistant_message_for_completion(%{tool_calls: tool_calls}) do
    %{
      role: "assistant",
      content: "",
      tool_calls: Enum.map(tool_calls, & &1.raw)
    }
  end

  @failed_tool_note "This tool call failed. Tell the user which tool failed and the error " <>
                      "above. Do not answer from guesses or invent modules, files or " <>
                      "functions to fill the gap. You may retry with corrected arguments."

  @doc """
  Adds guidance to failed, partial and empty tool results. Small models tend to treat a
  failed tool as permission to guess; a note right next to the error is far
  harder to ignore than a rule thousands of tokens earlier in the prompt.

  A result that carries a `:truncated` flag also gets an explicit `:complete`
  field, and a partial one gets the exact follow-up call in its `:note`. The
  cursor alone (`next_entry`, `next_line`) is a bare number buried in JSON;
  models read the note and ignore the number.

  `tool_name` names the tool in that follow-up call. It is optional so callers
  that only have the result keep working.
  """
  @spec annotate_tool_result(map(), String.t() | nil) :: map()
  def annotate_tool_result(result, tool_name \\ nil)

  def annotate_tool_result(%{ok: false} = result, _tool_name),
    do: Map.put(result, :note, @failed_tool_note)

  def annotate_tool_result(
        %{ok: true, result: %{truncated: true, next_entry: next} = page} = result,
        tool_name
      )
      when is_integer(next) do
    partial(result, page, tool_name, "start_entry", next, entry_range(page))
  end

  def annotate_tool_result(
        %{ok: true, result: %{truncated: true, next_line: next} = page} = result,
        tool_name
      )
      when is_integer(next) do
    partial(result, page, tool_name, "start_line", next, line_range(page))
  end

  def annotate_tool_result(%{ok: true, result: %{matches: _, truncated: true} = page} = result, _) do
    result
    |> put_complete(page, false)
    |> Map.put(
      :note,
      "Search is partial. Narrow the path or query before drawing conclusions."
    )
  end

  def annotate_tool_result(%{ok: true, result: %{matches: []}} = result, _tool_name) do
    Map.put(
      result,
      :note,
      "No literal match in scope. Retry without extension filters. For dynamic labels, search a selector or symbol and follow imports to the definition."
    )
  end

  # Truncated with no cursor to resume from: say so rather than let the model
  # read a prefix as the whole thing.
  def annotate_tool_result(%{ok: true, result: %{truncated: true} = page} = result, _tool_name) do
    result
    |> put_complete(page, false)
    |> Map.put(
      :note,
      "Partial result, and this tool cannot resume from here. Narrow the request before drawing conclusions."
    )
  end

  def annotate_tool_result(%{ok: true, result: %{truncated: false} = page} = result, _tool_name),
    do: put_complete(result, page, true)

  def annotate_tool_result(result, _tool_name) when is_map(result), do: result

  defp partial(result, page, tool_name, argument, next, returned) do
    result
    |> put_complete(page, false)
    |> Map.put(
      :note,
      "Partial: #{returned}. Not everything. Call #{tool_name || "this tool"} again with the " <>
        "same arguments and #{argument}=#{next} for the next page; repeat until a page has " <>
        "complete=true. Do not answer from this page alone."
    )
  end

  defp put_complete(result, page, complete?),
    do: Map.put(result, :result, Map.put(page, :complete, complete?))

  defp entry_range(%{start_entry: start, count: count} = page) do
    "entries #{start}-#{start + count - 1}#{of_path(page)}"
  end

  defp entry_range(page), do: "part of the listing#{of_path(page)}"

  defp line_range(%{start_line: start, end_line: last} = page) do
    "lines #{start}-#{last}#{of_path(page)}"
  end

  defp line_range(page), do: "part of the content#{of_path(page)}"

  defp of_path(%{path: "."}), do: ""
  defp of_path(%{path: path}) when is_binary(path), do: " of #{path}"
  defp of_path(_page), do: ""

  defp strip_replayed_content(content) when is_binary(content),
    do: Llm.ModelOutput.strip_reasoning(content)

  defp strip_replayed_content(content), do: content

  defp execute_tool_call(%{name: name, arguments: arguments}) do
    Llm.VeniceRun.tool(name, arguments)
    Logger.debug("Executing tool #{name} with arguments=#{inspect(arguments)}")

    case Llm.ToolRouter.call(name, arguments) do
      {:ok, result} ->
        %{
          ok: true,
          result: result
        }

      {:error, error} ->
        %{
          ok: false,
          error: error
        }
    end
  rescue
    error ->
      %{
        ok: false,
        error: %{
          error: "tool_execution_exception",
          message: Exception.message(error),
          exception: inspect(error)
        }
      }
  end

  # Tool results are capped so one large file read cannot overflow the
  # model's context window (editor_read_file allows up to 200 KB).
  defp tool_result_message(result, tool_call, limit) do
    Llm.Client.tool_result_message(tool_call, encode_result(result, tool_call, limit))
  end

  # Executing a tool is already rescued above, but encoding its result was not,
  # so a result whose shape the pager did not expect took the whole run down
  # instead of coming back as one failed tool call. The model can retry a tool;
  # it cannot retry a run.
  defp encode_result(result, tool_call, limit) do
    Llm.ToolLoop.Page.encode(result, limit, tool_call.name)
  rescue
    error ->
      Logger.error(
        "Encoding #{tool_call.name} result failed:\n" <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      Jason.encode!(%{
        ok: false,
        error: %{
          error: "tool_result_encoding_failed",
          tool: tool_call.name,
          message: Exception.message(error)
        }
      })
  end

  defp opts_after_tool_round(opts) do
    case Keyword.get(opts, :tool_choice) do
      "required" ->
        Keyword.put(opts, :tool_choice, "auto")

      %{} ->
        Keyword.put(opts, :tool_choice, "auto")

      _ ->
        opts
    end
  end

  @doc """
  The message sent when the tool-round limit is hit. It repeats the user's
  original question: after several rounds of tool results the question is
  thousands of characters back, and small models otherwise answer whatever
  they were investigating last instead of what was asked.
  """
  @spec final_answer_instruction(
          [message()],
          pos_integer()
          | :context_full
          | :evidence_ready
          | :cost_reserve
          | :no_progress
          | :output_limit
          | :review_target
        ) :: String.t()
  def final_answer_instruction(messages, reason) when is_list(messages) do
    question_section =
      case original_question(messages) do
        nil -> ""
        question -> "\nThe question you must answer:\n#{question}\n"
      end

    why =
      case reason do
        :review_target ->
          "The review reached its soft usage target. Label missing evidence."

        :output_limit ->
          "The previous request ran out of output tokens. Answer briefly from existing evidence."

        :evidence_ready ->
          "Each objective has a cited finding. Check its interpretation."

        :cost_reserve ->
          "The remaining budget is reserved for this answer."

        :no_progress ->
          "Three rounds added no new evidence."

        :context_full ->
          "The context window is full, so no more tool results fit. Treat this run as incomplete. " <>
            "If the user requested edits, explicitly say whether a file-writing tool succeeded; " <>
            "never present suggested code as an applied edit. State the exact evidence and the " <>
            "next file range or command needed to resume."

        max_rounds ->
          "You have reached the maximum tool-call round limit of #{max_rounds}."
      end

    """
    Stop using tools now.

    #{why}
    #{question_section}
    Answer that question directly, using only the tool results and conversation context already available.
    If the gathered context is incomplete, say exactly what is missing.
    """
  end

  @question_marker "User question:"
  @max_question_chars 1_500

  @doc """
  The question from the latest user message. Editor requests put context first
  and the question after a `User question:` line; for those only the question
  is returned. Plain prompts are returned whole. Capped at 1,500 characters.
  """
  @spec original_question([message()]) :: String.t() | nil
  def original_question(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn message ->
      if message_role(message) == "user", do: message_content(message)
    end)
    |> question_text()
  end

  defp question_text(content) when is_binary(content) do
    question =
      case String.split(content, @question_marker) do
        [_only] -> content
        parts -> List.last(parts)
      end
      |> String.trim()

    cond do
      question == "" ->
        nil

      String.length(question) > @max_question_chars ->
        String.slice(question, 0, @max_question_chars)

      true ->
        question
    end
  end

  defp question_text(parts) when is_list(parts) do
    Enum.find_value(parts, fn
      %{type: "text", text: text} -> question_text(text)
      %{"type" => "text", "text" => text} -> question_text(text)
      _ -> nil
    end)
  end

  defp question_text(_content), do: nil

  defp message_role(message), do: Map.get(message, :role) || Map.get(message, "role")
  defp message_content(message), do: Map.get(message, :content) || Map.get(message, "content")

  # `reason` is the round limit that was hit, or `:context_full`. The final
  # request carries no tool schemas, which frees their tokens too.
  defp finalize_from_context(messages, opts, stop_reason) do
    Llm.VeniceRun.finalizing(stop_reason)
    instruction = final_answer_instruction(messages, stop_reason)

    verification =
      if opts[:ledger] do
        "\nGive a concise report in at most 600 words. Start with the defects and unresolved items. " <>
          "Verify every claim against the excerpts and checked quotes. Cite paths and lines. " <>
          "A matching quote alone does not prove a finding. Label unsupported claims and missing coverage."
      else
        ""
      end

    final_messages =
      Investigation.guide(messages, opts) ++
        [
          %{
            role: "user",
            content: instruction <> verification
          }
        ]

    final_opts =
      opts
      |> Keyword.drop([:tools, :tool_choice, :ledger])
      |> Keyword.put(:max_tokens, final_limit(opts))

    ledger = opts[:ledger]

    with {:ok, final_messages, final_opts} <- fit_final(final_messages, final_opts) do
      case client(final_opts).chat_completion(final_messages, final_opts) do
        {:ok, %{content: content} = completion} when is_binary(content) ->
          case final_answer(completion, content) do
            {:ok, text} when is_binary(text) ->
              if opts[:ledger] && completion[:finish_reason] == "length" do
                Llm.VeniceRun.finalizing(:partial_output)

                Investigation.audit(
                  {:ok, "**Incomplete review — output limit reached.**\n\n" <> text},
                  opts
                )
              else
                Investigation.audit({:ok, text}, opts)
              end

            other ->
              other
          end

        {:error, {:reasoning_only, "length"}} when is_map(ledger) ->
          partial_report(ledger, stop_reason)

        {:ok, completion} ->
          {:ok, completion}

        {:error, reason} ->
          {:error, {:max_tool_rounds_exceeded, stop_reason, reason}}
      end
    end
  end

  defp final_limit(opts) do
    default = Keyword.get(opts, :max_tokens, 1_024)

    if opts[:ledger] && Llm.backend() == :venice do
      context = Llm.Venice.setting(:context_size, 131_072)

      case Integer.parse(System.get_env("VENICE_FINAL_MAX_OUTPUT", "")) do
        {n, ""} when n > 0 and n <= div(context, 2) -> n
        _ -> default
      end
    else
      default
    end
  end

  defp partial_report(ledger, reason) do
    Llm.VeniceRun.finalizing(:partial_output)
    Llm.SourceMemory.save(ledger.memory)
    stop = if is_integer(reason), do: :round_limit, else: reason
    Logger.warning("Investigation stopped at #{stop}. No visible final text before output limit.")

    sources =
      ledger.sources
      |> Enum.take(12)
      |> Enum.map_join("\n", fn [path, first, last, _] ->
        "- `#{path}:#{first}-#{last || first}`"
      end)

    objectives =
      ledger.plan
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {question, id} ->
        case ledger.checked[id] do
          nil -> "- Unverified — #{question}"
          fact -> "- Recorded finding at `#{fact["path"]}:#{fact["line"]}` — #{fact["finding"]}"
        end
      end)

    {:ok,
     """
     **Incomplete review — local evidence summary only.**

     Tool stop: #{stop}. The model exhausted its output allowance before producing a visible answer.
     Recorded findings still require review.

     #{objectives}

     Recent source ranges (#{map_size(ledger.lines)} indexed lines across the investigation)

     #{if sources == "", do: "No source ranges recorded.", else: sources}
     #{SymbrellaCore.Evidence.report(ledger.evidence)}
     """}
  end

  defp fit_final(messages, opts) do
    case fit_budget(messages, opts, []) do
      {:ok, messages, opts} -> {:ok, messages, opts}
      {:over_budget, _messages, _opts} -> {:error, {:context_overflow, :after_compaction}}
    end
  end
end
