defmodule Llm.BudgetAllocationTest do
  @moduledoc """
  Related context is weighted, not fixed. Counted as fixed it crowded out the
  buffer holding the file the user named, so on a small window that file
  arrived as a stub and the model re-read it through the tool loop.
  """

  use ExUnit.Case, async: true

  describe "first_request_allocation/3" do
    test "related context is capped rather than taking what it asks for" do
      allocation =
        Llm.Budget.first_request_allocation(20_000, 2_000,
          history: 0,
          buffers: 100_000,
          related: 100_000,
          snippets: 0
        )

      available = div(20_000 * 3, 5) - 2_000

      # Related is held to its weighted share however much it asks for.
      assert allocation[:related] == floor(available * 0.18)

      # Buffers get their own share plus whatever history and snippets did not
      # want, since allocate/2 hands leftover room to the parts still asking
      # for it, in order.
      assert allocation[:buffers] == available - allocation[:related]

      # The named file outranks the discovered ones.
      assert allocation[:buffers] > allocation[:related]
    end

    test "a named file gets more room than it did when related was fixed" do
      prompt_chars = 20_000
      base_fixed = 2_000
      related_chars = 3_000

      # Before: related counted against fixed_chars, buffers took 0.55 of what
      # was left. After: related is weighted and fixed_chars holds only the
      # system message and question.
      before_buffers =
        Llm.Budget.allocate(div(prompt_chars * 3, 5) - (base_fixed + related_chars),
          history: {0, 0.15},
          buffers: {100_000, 0.55},
          snippets: {0, 0.30}
        )[:buffers]

      after_buffers =
        Llm.Budget.first_request_allocation(prompt_chars, base_fixed,
          history: 0,
          buffers: 100_000,
          related: related_chars,
          snippets: 0
        )[:buffers]

      assert after_buffers > before_buffers
    end

    test "room related context does not need goes to the other parts" do
      generous =
        Llm.Budget.first_request_allocation(20_000, 2_000,
          history: 0,
          buffers: 100_000,
          related: 0,
          snippets: 0
        )

      stingy =
        Llm.Budget.first_request_allocation(20_000, 2_000,
          history: 0,
          buffers: 100_000,
          related: 100_000,
          snippets: 0
        )

      assert generous[:related] == 0
      assert generous[:buffers] > stingy[:buffers]
    end

    test "omitting :related keeps the call working for callers that have none" do
      allocation =
        Llm.Budget.first_request_allocation(20_000, 2_000, history: 0, buffers: 5_000)

      assert allocation[:related] == 0
      assert allocation[:buffers] == 5_000
    end

    test "nothing is allocated when fixed content already fills the window" do
      allocation =
        Llm.Budget.first_request_allocation(5_000, 50_000,
          history: 1_000,
          buffers: 1_000,
          related: 1_000,
          snippets: 1_000
        )

      assert allocation[:buffers] == 0
      assert allocation[:related] == 0
    end
  end
end
