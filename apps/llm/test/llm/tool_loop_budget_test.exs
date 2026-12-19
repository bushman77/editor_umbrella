defmodule Llm.ToolLoopBudgetTest do
  # Not async: sets :llm application env (context size) and the trusted root.
  use ExUnit.Case, async: false

  alias Llm.Budget
  alias Llm.Test.ScriptedClient
  alias Llm.ToolLoop

  @context_size 49_152
  @max_tokens 4_096
  @question "Where is the 500-credit payout added, and what stops it paying twice?"
  # Room left under the budget by the padded request: enough that it fits with
  # the tool schemas, far less than one large read's result.
  @slack_tokens 20

  setup do
    saved = Map.new([:context_size, :max_tokens], &{&1, Application.fetch_env(:llm, &1)})
    Application.put_env(:llm, :context_size, @context_size)
    Application.put_env(:llm, :max_tokens, 16_384)

    root = Path.join(System.tmp_dir!(), "tool_loop_budget_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    # Six large source files: together far more than the context window.
    for i <- 1..6 do
      body = String.duplicate("  def step_#{i}(x), do: x + #{i} # payout ledger credits\n", 600)
      File.write!(Path.join(root, "file_#{i}.ex"), "defmodule F#{i} do\n#{body}end\n")
    end

    on_exit(fn ->
      File.rm_rf!(root)

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    %{root: root, budget: Budget.context_budget(max_tokens: @max_tokens)}
  end

  defp request_messages(history \\ []) do
    [%{role: "system", content: "You are a local editor assistant."}] ++
      history ++
      [%{role: "user", content: "Selected file: (none)\n\nUser question:\n#{@question}"}]
  end

  defp read_calls(root, count) do
    for i <- 1..count do
      ScriptedClient.tool_call("call_#{i}", "editor_read_file", %{
        "root" => root,
        "path" => "file_#{i}.ex"
      })
    end
  end

  defp run(messages, root, extra_opts \\ []) do
    ToolLoop.run(
      messages,
      [
        client: ScriptedClient,
        token_counter: &Budget.estimate_tokens/1,
        workspace_root: root,
        max_tool_rounds: 8,
        max_tokens: @max_tokens
      ] ++ extra_opts
    )
  end

  test "six rounds of large reads never exceed the context budget", %{root: root, budget: budget} do
    ScriptedClient.script(read_calls(root, 6) ++ [ScriptedClient.answer("It is in story.ex.")])

    assert run(request_messages(), root) == {:ok, "It is in story.ex."}

    requests = ScriptedClient.requests()
    assert length(requests) == 7

    for request <- requests do
      assert Budget.request_tokens(request.messages, request.tools) <= budget
    end

    # The reads together were several times the window, so some were compacted.
    last = List.last(requests).messages
    assert Enum.any?(last, &Llm.ToolLoop.Compaction.compacted?/1)
  end

  test "every tool call keeps its result and no result is orphaned", %{root: root} do
    ScriptedClient.script(read_calls(root, 6) ++ [ScriptedClient.answer("done")])
    {:ok, _answer} = run(request_messages(), root)

    for request <- ScriptedClient.requests() do
      assert_paired(request.messages)
    end
  end

  test "the user's question reaches every request word for word", %{root: root} do
    # About 35k estimated tokens of history: it fits the first request, but not
    # beside a full newest read once older reads are already compacted.
    history = [
      %{role: "user", content: String.duplicate("old question ", 4_000)},
      %{role: "assistant", content: String.duplicate("old answer ", 4_000)}
    ]

    ScriptedClient.script(read_calls(root, 6) ++ [ScriptedClient.answer("done")])
    {:ok, _answer} = run(request_messages(history), root)

    for request <- ScriptedClient.requests() do
      assert Enum.any?(request.messages, &(content(&1) =~ @question))
      assert hd(request.messages).role == "system"
    end

    [first | _] = requests = ScriptedClient.requests()
    assert Enum.any?(first.messages, &(content(&1) =~ "old answer"))

    # When older reads were compacted and it still did not fit, the old turn
    # was dropped whole, while the newest read stayed as returned.
    last = List.last(requests).messages
    refute Enum.any?(last, &(content(&1) =~ "old answer"))
    refute Enum.any?(last, &(content(&1) =~ "old question"))
    newest = Enum.find(Enum.reverse(last), &(&1[:role] == "tool"))
    refute Llm.ToolLoop.Compaction.compacted?(newest)
  end

  test "when even compaction cannot make room, it stops without calling the model", %{root: root} do
    huge = %{role: "user", content: "User question:\n" <> String.duplicate("context ", 70_000)}
    ScriptedClient.script([ScriptedClient.answer("never sent")])

    assert run([%{role: "system", content: "rules"}, huge], root) ==
             {:error, {:context_overflow, :after_compaction}}

    assert ScriptedClient.requests() == []
  end

  test "a full context ends with a tool-free answer request", %{root: root, budget: budget} do
    # A current request so large that, after the first read, only a
    # tool-free request still fits.
    #
    # The padding is derived from the budget rather than fixed: the request has
    # to land just inside it, and a fixed size silently stops doing that when
    # the tool schemas change size.
    padding = %{role: "user", content: fill_to_budget(budget, @slack_tokens)}

    ScriptedClient.script(read_calls(root, 1) ++ [ScriptedClient.answer("final")])
    assert {:ok, "final"} = run([%{role: "system", content: "rules"}, padding], root)

    assert [first, last] = ScriptedClient.requests()
    assert first.tools != []
    assert last.tools == []
    assert List.last(last.messages).content =~ "The context window is full"
  end

  # Text that brings a `[system, user]` request with the tool schemas to
  # `slack` tokens below `budget`. `Budget.estimate_tokens/1` charges
  # ceil(chars * 11 / 30), and each "x " repeat is two characters.
  defp fill_to_budget(budget, slack) do
    header = "User question:\n#{@question}\n"

    frame = [
      %{role: "system", content: "rules"},
      %{role: "user", content: header}
    ]

    room =
      budget -
        Budget.request_tokens(frame, Llm.ToolRouter.tools(), counter: &Budget.estimate_tokens/1) -
        slack

    header <> String.duplicate("x ", div(room * 30, 11 * 2))
  end

  defp content(message) do
    case Map.get(message, :content) || Map.get(message, "content") do
      text when is_binary(text) -> text
      _other -> ""
    end
  end

  # Every assistant tool call is answered by exactly one tool message, and
  # every tool message answers a call made before it.
  defp assert_paired(messages) do
    {_open, seen} =
      Enum.reduce(messages, {MapSet.new(), MapSet.new()}, fn message, {open, seen} ->
        case message do
          %{"role" => "assistant", "tool_calls" => calls} ->
            {Enum.reduce(calls, open, &MapSet.put(&2, &1["id"])), seen}

          %{role: "tool", tool_call_id: id} ->
            assert MapSet.member?(open, id), "tool result #{id} has no matching call"
            refute MapSet.member?(seen, id), "tool call #{id} answered twice"
            {open, MapSet.put(seen, id)}

          _other ->
            {open, seen}
        end
      end)

    calls =
      for %{"role" => "assistant", "tool_calls" => calls} <- messages,
          call <- calls,
          into: MapSet.new(),
          do: call["id"]

    assert calls == seen
  end
end
