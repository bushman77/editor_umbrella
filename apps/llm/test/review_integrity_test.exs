defmodule Llm.ReviewIntegrityTest do
  use ExUnit.Case, async: true
  alias Llm.{Review, ReviewIntegrity}

  test "full ranges before EOF are valid while partial final lines are not" do
    read = fn "editor_read_file", args ->
      text = if args["path"] == "a.ex", do: "first\nsecond\n", else: "first\nsec"
      {:ok, %{path: args["path"], start_line: 2, end_line: 3, truncated: true, content: text}}
    end

    assert Review.locate([unknown: "a.ex:2-3", unread: "b.ex:2-3"], "/example", read) == [
             "a.ex:2-3"
           ]
  end

  test "long web references are counted once without adding coverage" do
    read = fn "editor_read_file", args ->
      assert args["start_line"] == 1901
      assert args["end_line"] == 1968

      {:ok,
       %{
         path: "app.js",
         start_line: 1901,
         end_line: 1968,
         truncated: true,
         content: String.duplicate("const x = 1;\n", 68)
       }}
    end

    assert Review.locate(
             [
               unknown: "app.js:1901-1968",
               unknown: "app.js:1901-1968",
               unknown: "other.js:1-200"
             ],
             "/example",
             read
           ) == ["app.js:1901-1968"]
  end

  test "objective suggestions require a matching observed digest" do
    rows = [
      ["mix.exs", 4, "apps_path: \"apps\""],
      ["demo.ex", 1, "defmodule Demo do"],
      ["demo.ex", 3, "def start(_, _), do: :ok"],
      ["demo.ex", 7, "# TODO: implement"]
    ]

    lines = Map.new(rows, fn [p, n, text] -> {{p, n}, :crypto.hash(:sha256, text)} end)

    s = %{
      preflight: rows,
      memory: nil,
      lines: lines,
      checked: %{},
      plan: ["Architecture", "Main modules", "Entry points", "Incomplete implementations"]
    }

    assert Enum.all?(ReviewIntegrity.leads(s), fn [_, refs] -> length(refs) == 1 end)
    assert [4, []] in ReviewIntegrity.leads(%{s | lines: Map.delete(lines, {"demo.ex", 7})})
    assert ReviewIntegrity.receipts(s) == ""
  end

  test "warn about inference from empty state without treating it as proof" do
    assert ReviewIntegrity.caution("Runtime stub state: init/1 returns an empty struct") =~
             "callbacks"

    assert ReviewIntegrity.caution("The supervisor starts the task.") == ""
  end

  test "reports distinct references separately from uncovered mentions" do
    s = %{memory: %{items: []}, lines: %{}}
    assert {:ok, report} = Llm.Investigation.audit({:ok, "a.ex:2 a.ex:2 b.ex:3"}, ledger: s)
    assert report =~ "3 uncovered mentions (2 distinct"
  end
end
