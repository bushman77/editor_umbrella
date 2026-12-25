defmodule Llm.BudgetTest do
  # Not async: some tests change :llm application env.
  use ExUnit.Case, async: false

  alias Llm.Budget
  alias Llm.ToolRouter

  setup do
    saved =
      Map.new(
        [:context_size, :max_tokens, :tool_result_max_chars],
        &{&1, Application.fetch_env(:llm, &1)}
      )

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)
    end)

    Application.delete_env(:llm, :tool_result_max_chars)
    :ok
  end

  test "prompt budget leaves room for the answer and fixed overhead" do
    # 32_768 - 4_096 output - 3_000 overhead = 25_672 tokens * 3 chars
    assert Budget.prompt_char_budget(context_size: 32_768, max_tokens: 4_096) == 77_016
  end

  test "a 16k window gets a much smaller budget than a 49k one" do
    small = Budget.prompt_char_budget(context_size: 16_384, max_tokens: 4_096)
    large = Budget.prompt_char_budget(context_size: 49_152, max_tokens: 4_096)

    assert small == (16_384 - 4_096 - 3_000) * 3
    assert large > small * 3
  end

  test "a huge configured output size never reserves more than half the window" do
    assert Budget.prompt_char_budget(context_size: 49_152, max_tokens: 40_000) ==
             (49_152 - 24_576 - 3_000) * 3
  end

  test "falls back to :llm config and never drops below the floor" do
    Application.put_env(:llm, :context_size, 16_384)
    Application.put_env(:llm, :max_tokens, 4_096)
    assert Budget.prompt_char_budget() == (16_384 - 4_096 - 3_000) * 3

    assert Budget.prompt_char_budget(context_size: 4_096, max_tokens: 2_048) == 4_000
  end

  test "tool result limit is a third of the prompt budget unless configured" do
    Application.put_env(:llm, :context_size, 32_768)
    Application.put_env(:llm, :max_tokens, 4_096)
    assert Budget.tool_result_char_limit() == div(77_016, 3)

    Application.put_env(:llm, :tool_result_max_chars, 5_000)
    assert Budget.tool_result_char_limit() == 5_000
  end

  describe "overhead that the flat baseline does not cover" do
    test ":extra_overhead_tokens adds to the baseline, :overhead_tokens replaces it" do
      plain = Budget.prompt_char_budget(context_size: 32_768, max_tokens: 4_096)

      added =
        Budget.prompt_char_budget(
          context_size: 32_768,
          max_tokens: 4_096,
          extra_overhead_tokens: 1_024
        )

      replaced =
        Budget.prompt_char_budget(
          context_size: 32_768,
          max_tokens: 4_096,
          overhead_tokens: 1_024
        )

      assert added == plain - 1_024 * 3
      # Replacing a 3_000 baseline with 1_024 hands the prompt MORE room, which
      # is why a projector reserve has to be added rather than substituted.
      assert replaced > plain
    end

    test "tools_tokens counts the schemas plus the template's allowance" do
      assert Budget.tools_tokens([]) == 0

      tools = Llm.ToolRouter.tools()
      assert Budget.tools_tokens(tools) > Budget.estimate_tokens(Jason.encode!(tools))
    end

    test "the tool result cap prices in the schemas sent with every request" do
      opts = [context_size: 8_192, max_tokens: 2_048]
      tools = Llm.ToolRouter.tools()

      blind = Budget.tool_result_char_limit(opts)
      priced = Budget.tool_result_char_limit(Keyword.put(opts, :tools, tools))

      assert priced < blind
    end

    test "one tool result never exceeds what the prompt has left after the schemas" do
      # What the runner actually sends: compacted once the schemas crowd the
      # window. Pricing Llm.ToolRouter.tools/0 here would measure a path the
      # runner never takes on exactly the windows where this matters.
      for {context, output} <- [
            {8_192, 2_048},
            {16_384, 3_072},
            {32_768, 4_096},
            {49_152, 16_384}
          ] do
        budget = Budget.context_budget(context_size: context, max_tokens: output)
        raw = Llm.ToolRouter.tools()

        tools =
          if Budget.schemas_crowd?(raw, budget), do: ToolRouter.compact_schemas(raw), else: raw

        opts = [context_size: context, max_tokens: output, tools: tools]
        remaining = budget - Budget.tools_tokens(tools)

        cap_tokens =
          Budget.estimate_tokens(String.duplicate("x", Budget.tool_result_char_limit(opts)))

        assert cap_tokens < remaining,
               "on a #{context} window one result may be #{cap_tokens} tokens " <>
                 "but only #{remaining} remain after the tool schemas"
      end
    end

    test "compacting the schemas is what makes the smallest window usable" do
      raw = Llm.ToolRouter.tools()
      budget = Budget.context_budget(context_size: 8_192, max_tokens: 2_048)

      assert Budget.schemas_crowd?(raw, budget),
             "the 8K profile is the case compaction exists for; if the schemas no " <>
               "longer crowd it, this guard and the runner's branch are both dead"

      compacted = ToolRouter.compact_schemas(raw)

      assert Budget.tools_tokens(compacted) < Budget.tools_tokens(raw)

      # Room for content, not just room to not overflow.
      assert budget - Budget.tools_tokens(compacted) > div(budget, 3)
    end
  end

  test "truncate keeps short text and marks cut text" do
    assert Budget.truncate("short", 10) == "short"

    cut = Budget.truncate(String.duplicate("a", 50), 20)

    assert String.starts_with?(
             cut,
             String.duplicate("a", 20) <> "\n\n[truncated 30 of 50 characters"
           )

    refute String.contains?(cut, String.duplicate("a", 21))
  end

  describe "whole-request measurement" do
    test "context_budget reserves the request's output and a safety margin" do
      # 49,152 - 4,096 output - 983 (2% of the window)
      assert Budget.context_budget(context_size: 49_152, max_tokens: 4_096) == 44_073
      # Output never takes more than half the window; safety is at least 256.
      assert Budget.context_budget(context_size: 8_192, max_tokens: 50_000) == 8_192 - 4_096 - 256
    end

    test "request_tokens counts contents, tool calls, schemas and template overhead" do
      counter = &String.length/1
      call = %{"id" => "c1", "function" => %{"name" => "x", "arguments" => "{}"}}

      messages = [
        %{role: "user", content: String.duplicate("a", 100)},
        %{"role" => "assistant", "content" => nil, "tool_calls" => [call]},
        %{role: "tool", tool_call_id: "c1", content: String.duplicate("b", 50)}
      ]

      tools = [%{type: "function", function: %{name: "x"}}]
      no_tools = Budget.request_tokens(messages, [], counter: counter)

      assert no_tools == 32 + 3 * 8 + 100 + 50 + String.length(Jason.encode!([call]))

      assert Budget.request_tokens(messages, tools, counter: counter) ==
               no_tools + 200 + String.length(Jason.encode!(tools))
    end

    test "estimate_tokens is conservative" do
      assert Budget.estimate_tokens("") == 0
      assert Budget.estimate_tokens(String.duplicate("x", 300)) == 110
    end
  end

  describe "allocate/2" do
    test "each part gets its share, then unused room flows to parts still short" do
      assert Budget.allocate(1_000,
               history: {100, 0.2},
               buffers: {900, 0.5},
               snippets: {900, 0.3}
             ) ==
               [history: 100, buffers: 600, snippets: 300]
    end

    test "never hands out more than is available or than a part wants" do
      parts = [history: {50, 0.5}, buffers: {50, 0.5}]
      assert Budget.allocate(1_000, parts) == [history: 50, buffers: 50]
      assert Budget.allocate(0, parts) == [history: 0, buffers: 0]
      assert Budget.allocate(-5, parts) == [history: 0, buffers: 0]
    end
  end

  describe "Llm.TokenCount" do
    test "falls back to the estimate when llama-server cannot tokenize" do
      saved = Application.fetch_env(:llm, :port)
      {:ok, socket} = :gen_tcp.listen(0, [])
      {:ok, free_port} = :inet.port(socket)
      :gen_tcp.close(socket)
      Application.put_env(:llm, :port, free_port)

      on_exit(fn ->
        :ets.delete(:llm_token_counts, :retry_at)

        case saved do
          {:ok, port} -> Application.put_env(:llm, :port, port)
          :error -> Application.delete_env(:llm, :port)
        end
      end)

      text = "defmodule Unreachable do end #{System.unique_integer()}"
      assert Llm.TokenCount.count(text) == Budget.estimate_tokens(text)
      refute Llm.TokenCount.exact_available?()
      assert Llm.TokenCount.count("") == 0
    end
  end

  describe "first_request_allocation/3" do
    test "keeps two fifths free for tool rounds and splits the rest 10/42/16/10/22" do
      # 126_168 * 3/5 = 75_700, minus 5_700 fixed = 70_000 to share. Every part
      # wants at least its share here, so nothing is redistributed and the
      # weights show through directly.
      assert Budget.first_request_allocation(126_168, 5_700,
               history: 12_000,
               buffers: 48_000,
               related: 20_000,
               memory: 8_000,
               snippets: 42_056
             ) == [
               history: 7_000,
               buffers: 29_400,
               related: 11_200,
               memory: 7_000,
               snippets: 15_400
             ]
    end

    test "room a part does not need goes to the others" do
      assert Budget.first_request_allocation(126_168, 5_700,
               history: 0,
               buffers: 0,
               related: 0,
               snippets: 42_056
             ) == [history: 0, buffers: 0, related: 0, memory: 0, snippets: 42_056]
    end

    test "fixed parts larger than the room leave nothing to share" do
      assert Budget.first_request_allocation(10_000, 9_000,
               history: 1_000,
               buffers: 1_000,
               related: 1_000,
               snippets: 1_000
             ) == [history: 0, buffers: 0, related: 0, memory: 0, snippets: 0]
    end
  end

  test "estimate_tokens measures text that is not UTF-8 in bytes instead of raising" do
    assert Budget.estimate_tokens(<<0xFF, 0xFE, 0xFD>> <> String.duplicate("a", 297)) == 110
  end
end
