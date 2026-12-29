defmodule Llm.GuiPolicyTest do
  use ExUnit.Case, async: true

  alias Llm.Investigation

  test "read-only dispatch rejects unadvertised and unsafe tools without a ledger" do
    read = %{function: %{name: "editor_read_file"}}
    write = %{function: %{name: "editor_write_file"}}
    assert Investigation.read_tools([write, read]) == [read]
    opts = [read_only: true, tools: [read, write]]

    for name <- ~w(editor_write_file editor_search_workspace mix_run record_evidence future_tool) do
      assert %{ok: false} =
               Investigation.execute(%{name: name}, opts, fn _ -> flunk("unexpected dispatch") end)
    end

    assert %{ok: true} =
             Investigation.execute(%{name: "editor_read_file"}, opts, fn _ -> %{ok: true} end)

    assert %{ok: true} =
             Investigation.execute(%{name: "editor_write_file"}, [], fn _ -> %{ok: true} end)
  end

  test "a ledger enforces policy even without an explicit read-only option" do
    assert %{ok: false} =
             Investigation.execute(%{name: "mix_run"}, [ledger: %{}, tools: []], fn _ ->
               flunk("unexpected dispatch")
             end)
  end

  test "observer tags progress and is removed on task failure" do
    ref = make_ref()

    assert_raise RuntimeError, fn ->
      Llm.VeniceRun.watch(self(), ref, fn ->
        Llm.VeniceRun.progress(%{quotes: 1})
        raise "stop"
      end)
    end

    assert_received {:llm_progress, ^ref, %{quotes: 1}}
    Llm.VeniceRun.progress(%{quotes: 2})
    refute_received {:llm_progress, _, _}
  end
end
