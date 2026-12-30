defmodule Llm.InvestigationTest do
  use ExUnit.Case, async: false
  alias Llm.Investigation

  setup do
    port = System.get_env("VENICE_BONSAI_PORT")
    System.delete_env("VENICE_BONSAI_PORT")
    on_exit(fn -> if port, do: System.put_env("VENICE_BONSAI_PORT", port) end)
    tools = for name <- ~w(editor_read_file editor_write_file), do: %{function: %{name: name}}
    opts = Investigation.start(tools: tools, investigate: "Review the counter. Cite sources.")
    %{opts: opts, state: opts[:ledger]}
  end

  defp observe(s, name, result) do
    msg = %{role: "tool", content: Jason.encode!(%{ok: true, result: result})}
    Investigation.advance(s, [%{name: name}], [%{role: "assistant"}, msg])
  end

  defp read(s, first, content) do
    observe(s, "editor_read_file", %{path: "counter.ex", start_line: first, content: content})
  end

  defp record(opts, quote) do
    args = %{
      "objective" => 1,
      "path" => "counter.ex",
      "line" => 2,
      "quote" => quote,
      "finding" => "Uses a process"
    }

    Investigation.execute(%{name: "record_evidence", arguments: args}, opts, fn _ -> flunk() end)
  end

  test "plan excludes citation instructions and limits advertised tools", %{opts: opts} do
    assert opts[:ledger].plan == ["Review the counter."]
    assert Enum.map(opts[:tools], & &1.function.name) == ["editor_read_file", "record_evidence"]

    for name <- ~w(editor_write_file editor_git_diff mix_run) do
      assert %{ok: false} = Investigation.execute(%{name: name}, opts, fn _ -> flunk() end)
    end
  end

  test "the production initialization path keeps all numbered investigation objectives" do
    prompt = """
    Investigate the current AI3D Studio workspace. Use editor_workspace_languages to identify the programming languages. Use editor_source_outline to inspect the C# exporter. Focus specifically on: tools/unreal/PreviewMeshExporter.cs tools/unreal/Program.cs tools/unreal/UnrealInterchange.csproj tools/unreal/Glb.cs Determine: 1. How static meshes are currently exported. 2. Where conventional LOD handling occurs. 3. Why Nanite-only meshes may fail. 4. Whether Nanite conversion support already exists. 5. Which functions would require modification. Cite exact source paths and line numbers. Distinguish verified findings from assumptions. Do not modify files. Do not execute commands. Preserve all existing uncommitted changes.
    """

    initialized = Investigation.start(tools: [], investigate: String.trim(prompt))
    assert length(initialized[:ledger].plan) == 5
    assert Enum.at(initialized[:ledger].plan, 0) =~ "How static meshes are currently exported"
    assert Enum.at(initialized[:ledger].plan, 4) =~ "Which functions would require modification"
  end

  test "accepts only observed quotes and invalidates changed citations", %{opts: opts, state: s} do
    s = read(s, 1, "defmodule Counter do\n  use GenServer\nend")
    opts = Keyword.put(opts, :ledger, s)
    assert %{ok: false} = record(opts, "use Agent")
    assert %{ok: true, result: result} = record(opts, "use GenServer")
    s = observe(s, "record_evidence", result)
    assert Investigation.stop(s) == :evidence_ready
    assert read(s, 2, "  use Agent").checked == %{}
  end

  test "overlap counts only previously seen lines and keeps complete pairs", %{state: s} do
    s = read(s, 1, "one\ntwo")
    s = read(s, 2, "two\nthree")
    s = read(s, 3, "three\nfour")
    assert s.overlaps == 2
    assert map_size(s.lines) == 4
    assert s.stale == 0
    assert [[%{role: "assistant"}, %{role: "tool"}], [_, _]] = s.recent
  end

  test "partial final lines cannot serve as evidence", %{opts: opts, state: s} do
    s =
      observe(s, "editor_read_file", %{
        path: "counter.ex",
        start_line: 2,
        content: "use GenServer",
        truncated: true
      })

    assert %{ok: false} = record(Keyword.put(opts, :ledger, s), "use GenServer")
  end

  test "three unproductive rounds trigger synthesis, fresh evidence resets it", %{state: s} do
    s =
      Enum.reduce(1..3, s, fn _, acc ->
        observe(acc, "editor_search_workspace", %{matches: []})
      end)

    assert Investigation.stop(s) == :no_progress
    refute Investigation.stop(read(s, 1, "def run, do: :ok"))
  end

  test "citation check flags unobserved paths without discarding the answer", %{state: s} do
    opts = [ledger: read(s, 2, "use GenServer")]
    assert {:ok, "counter.ex:2"} = Investigation.audit({:ok, "counter.ex:2"}, opts)
    assert {:ok, answer} = Investigation.audit({:ok, "other.ex:77"}, opts)
    assert answer =~ "Citation check"
    assert answer =~ "other.ex:77"
  end

  test "citation audit separates observed source lines from lines retained for checking" do
    content = "first source line\nsecond source line\n"

    evidence =
      SymbrellaCore.Evidence.new(["Review the source"])
      |> SymbrellaCore.Evidence.ingest("editor_read_file", %{
        "path" => "source.cs",
        "start_line" => 1,
        "content" => content,
        "byte_size" => byte_size(content)
      })

    ledger = %{
      memory: %{items: []},
      lines: %{},
      evidence: evidence,
      plan: ["Review the source"],
      checked: %{}
    }

    assert {:ok, answer} = Investigation.audit({:ok, "source.cs:2"}, ledger: ledger)
    assert answer =~ "source.cs:2 (observed_unretained)"
    refute answer =~ "source.cs:2 (unread)"
  end

  test "ordinary loops keep the original options and tool execution" do
    assert Investigation.start(tools: []) == [tools: []]
    assert Investigation.execute(%{name: "test"}, [], fn _ -> :ok end) == :ok
  end

  defmodule FakeClient do
    def chat_completion(messages, opts) do
      if opts[:tools] do
        send(self(), :round)
        call = %{name: "editor_write_file", arguments: %{}, id: "blocked", raw: %{}}
        {:ok, %{tool_calls: [call], message: nil}}
      else
        send(self(), {:final, List.last(messages).content})
        send(self(), {:output_limit, opts[:max_tokens]})
        Process.get(:forced_result, {:ok, %{content: "Insufficient evidence.", tool_calls: []}})
      end
    end
  end

  test "both the stop and final no-tool request work in the real loop" do
    assert {:ok, "Insufficient evidence."} =
             Llm.ToolLoop.run([%{role: "user", content: "Review counter"}],
               client: FakeClient,
               tools: [],
               investigate: "Review counter",
               max_tool_rounds: 8,
               token_counter: &Llm.Budget.estimate_tokens/1
             )

    assert_received :round
    assert_received :round
    assert_received :round
    refute_received :round
    assert_received {:final, instruction}
    assert instruction =~ "Three rounds"
    assert instruction =~ "Review counter"
  end

  test "a stalled investigation returns local coverage after a reasoning-only final call" do
    Process.put(:forced_result, {:error, {:reasoning_only, "length"}})
    assert {:ok, text} = run_stalled()
    assert text =~ "Incomplete review"
    assert text =~ "no_progress"
    assert text =~ "Unverified"
    assert_received {:final, _}
    refute_received {:final, _}
  end

  test "visible truncated output remains available and marked incomplete" do
    Process.put(
      :forced_result,
      {:ok, %{content: "Partial finding", finish_reason: "length", tool_calls: []}}
    )

    assert {:ok, text} = run_stalled()
    assert text =~ "Incomplete review"
    assert text =~ "Partial finding"
  end

  test "Venice final allowance is applied to synthesis" do
    backend = Application.fetch_env(:llm, :backend)
    old = System.get_env("VENICE_FINAL_MAX_OUTPUT")

    on_exit(fn ->
      if old,
        do: System.put_env("VENICE_FINAL_MAX_OUTPUT", old),
        else: System.delete_env("VENICE_FINAL_MAX_OUTPUT")

      case backend do
        {:ok, value} -> Application.put_env(:llm, :backend, value)
        :error -> Application.delete_env(:llm, :backend)
      end
    end)

    Application.put_env(:llm, :backend, :venice)
    System.put_env("VENICE_FINAL_MAX_OUTPUT", "16384")
    assert {:ok, _} = run_stalled()
    assert_received {:output_limit, 16_384}
  end

  defp run_stalled do
    Llm.ToolLoop.run([%{role: "user", content: "Review counter"}],
      client: FakeClient,
      tools: [],
      investigate: "Review counter",
      max_tokens: 1024,
      max_tool_rounds: 8,
      token_counter: &Llm.Budget.estimate_tokens/1
    )
  end
end
