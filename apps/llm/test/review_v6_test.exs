defmodule Llm.ReviewV6Test do
  use ExUnit.Case, async: true
  alias Llm.{Investigation, Review}

  test "research topics are separate from file-edit constraints" do
    assert Review.objectives([
             "Explore the current workspace.",
             "Identify its architecture, main modules, application entry points and incomplete implementations.",
             "Do not modify any files."
           ]) == [
             "Identify its architecture",
             "Identify main modules",
             "Identify application entry points",
             "Identify incomplete implementations."
           ]
  end

  test "numbered objectives do not turn list markers into objective text" do
    assert Review.objectives([
             "1. Find the exporter.\n2. Find its validation.\n3. Find the GLB writer."
           ]) ==
             ["Find the exporter.", "Find its validation.", "Find the GLB writer."]
  end

  test "inline lower-case numbered questions split into substantive objectives" do
    assert Review.objectives([
             "Please answer these questions: 1. Which method throws when conventional LODs are missing? 2. Where is GLB written?"
           ]) == [
             "Which method throws when conventional LODs are missing?",
             "Where is GLB written?"
           ]
  end

  test "reuse successful calls only inside the current batch and preserve result order" do
    call = %{name: "editor_read_file", id: "first", arguments: %{"path" => "mix.exs"}}

    run = fn c ->
      send(self(), {:read, c.id})
      %{ok: true, result: %{content: "new"}}
    end

    assert [%{ok: true}, %{result: %{duplicate_of: "first"}}] =
             Review.batch([call, %{call | id: "second"}], run)

    assert_received {:read, "first"}
    refute_received {:read, "second"}
    Review.batch([call], run)
    assert_received {:read, "first"}
    assert [%{ok: false}, %{ok: false}] = Review.batch([call, call], fn _ -> %{ok: false} end)
  end

  test "changed and truncated pages never collapse" do
    text = String.duplicate("  use GenServer\n", 200)
    rows = Map.new(1..200, &{&1, "  use GenServer\n"})
    lines = Map.new(1..200, &{{"demo.ex", &1}, :crypto.hash(:sha256, "use GenServer")})
    file = %{rows: rows, size: byte_size(text)}
    state = %{lines: lines, evidence: %{files: %{"demo.ex" => file}}}
    page = %{path: "demo.ex", start_line: 1, content: text, byte_size: byte_size(text)}

    compact = fn p ->
      Review.compact(%{ok: true, result: p}, %{name: "editor_read_file"}, state)
    end

    assert %{result: %{v6_reused: true}} = compact.(page)
    assert %{result: %{content: ^text}} = compact.(Map.put(page, :truncated, true))
    changed = String.replace(text, "  use", " use ", global: false)
    assert %{result: %{content: ^changed}} = compact.(%{page | content: changed})
  end

  test "post-answer lookup is bounded and excludes unsafe paths and covered citations" do
    read = fn "editor_read_file", args ->
      send(self(), {:lookup, args["path"]})
      {:ok, %{path: args["path"], start_line: 2, end_line: 2, content: "use GenServer\n"}}
    end

    refs = [
      unknown: "../a.ex:2",
      covered: "known.ex:2",
      unread: "a.ex:2",
      unknown: "/tmp/b.ex:2",
      unknown: "test.exs:1-200"
    ]

    assert Review.locate(refs, "/workspace", read) == ["a.ex:2"]
    assert_received {:lookup, "a.ex"}
    refute_received {:lookup, _}
  end

  test "late checks leave the raw coverage unchanged and highlight evidence gaps" do
    s = %{memory: %{items: []}, lines: %{}, v6: true, plan: ["Review entry points"], checked: %{}}
    ref = make_ref()

    assert {:ok, report} =
             Llm.VeniceRun.watch(self(), ref, fn ->
               Investigation.audit({:ok, "missing.ex:2"}, ledger: s, tools: [])
             end)

    assert report =~ "Incomplete evidence"
    assert report =~ "missing.ex:2 (unknown)"
    assert_received {:llm_progress, ^ref, %{covered: 0, citations: 1}}
  end

  test "only a matching ranked line can supply an omitted quote" do
    line = "def run, do: :ok"
    memory = %{items: [], cues: MapSet.new(["run"]), round: 0}
    memory = Llm.SourceMemory.admit(memory, "job.ex", 3, line)

    s = %{
      plan: ["Review run"],
      checked: %{},
      v6: true,
      memory: memory,
      lines: %{{"job.ex", 3} => :crypto.hash(:sha256, line)}
    }

    args = %{"path" => "job.ex", "line" => 3, "objective" => 1, "finding" => "Defines run"}
    call = %{name: "record_evidence", arguments: args}
    run = fn _ -> flunk("no tool router required") end
    assert %{ok: true, result: %{quote: ^line}} = Investigation.execute(call, [ledger: s], run)
    assert %{ok: false} = Investigation.execute(call, [ledger: %{s | lines: %{}}], run)
    assert Review.warning(s) =~ "Incomplete evidence"
    assert Review.warning(%{s | checked: %{1 => args}}) == ""
  end
end
