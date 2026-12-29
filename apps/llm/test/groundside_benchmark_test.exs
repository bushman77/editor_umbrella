defmodule Llm.GroundsideBenchmarkTest do
  use ExUnit.Case, async: true
  alias Llm.Evaluation.Groundside

  setup do
    {files, cases} = Groundside.load!()
    %{files: files, cases: cases}
  end

  test "fixtures and positive and negative scorer controls", %{files: files, cases: cases} do
    assert length(cases) == 30
    assert :ok = Groundside.check!(files, cases)
    assert Enum.count(cases, &(&1["edit"] != nil)) == 5
  end

  test "each defect changes exactly one line, with the same question as its control", ctx do
    for q <- ctx.cases, q["edit"] != nil do
      dirty = Groundside.materialize(ctx.files, q)
      control = Enum.find(ctx.cases, &(&1["id"] == q["id"] <> "_control"))
      assert Groundside.prompt(q) == Groundside.prompt(control)
      assert Groundside.materialize(ctx.files, control) == ctx.files

      changes =
        for {path, clean} <- ctx.files,
            {a, b} <- Enum.zip(String.split(clean, "\n"), String.split(dirty[path], "\n")),
            a != b,
            do: path

      assert changes == [hd(q["edit"])]
    end
  end

  test "cross-file answer requires both observed anchors", %{cases: cases} do
    q = Enum.find(cases, &(&1["id"] == "groundside_008"))
    impl = "apps/spacenova/lib/spacenova/story/groundside.ex:61"
    test_ref = "apps/spacenova/test/spacenova/story/groundside_test.exs:34"
    text = "ANSWER equipment_drawn\nCITE #{impl} #{test_ref}"
    seen = MapSet.new([impl, test_ref])
    assert Groundside.grade(q, text, seen).passed
    refute Groundside.grade(q, text, MapSet.new([impl])).passed
    refute Groundside.grade(q, text <> " made_up.ex:1", seen).passed
    refute Groundside.grade(q, text <> "\nANSWER other", seen).passed
  end

  test "wrong answers cost money and missing prices don't count as free" do
    row = %{
      id: "a",
      passed: true,
      correct: true,
      usd: 0.01,
      priced: true,
      citations: ["a:1"],
      matched: 1,
      answer: "yes",
      seeded: true,
      status: :answered
    }

    miss = %{row | id: "a_control", passed: false, correct: false, seeded: false}
    result = Groundside.summary([row, miss])
    assert result.false_alarms == 1
    assert result.supported_detections == 1
    assert_in_delta result.usd_per_pass, 0.02, 0.000001
    assert is_nil(Groundside.summary([miss]).usd_per_pass)
    assert is_nil(Groundside.summary([row, %{miss | priced: false}]).usd_per_pass)
  end

  test "a missing checkout never changes the oracle" do
    statuses =
      Groundside.drift(
        Path.join(System.tmp_dir!(), "absent-#{System.unique_integer([:positive])}")
      )

    assert map_size(statuses) == 3
    assert Enum.all?(statuses, fn {_, status} -> status == :unavailable end)
  end

  test "presentation differences are accepted but prose and invented citations fail", %{
    cases: [q | _]
  } do
    path = "apps/spacenova/lib/spacenova/story/groundside.ex"
    refs = MapSet.new(["#{path}:12", "#{path}:17"])
    text = "**Answer:** `sol.groundside`\n**Cite:** `#{path}:12`, `#{path}:17`"
    assert Groundside.grade(q, text, refs).passed
    assert Groundside.grade(q, "```text\n#{text}\n```", refs).passed
    refute Groundside.grade(q, text <> "\nMore guesses", refs).passed
    refute Groundside.grade(q, text, MapSet.new()).passed
  end

  test "the model sees the evidence count without the answer key", %{cases: cases} do
    for q <- cases do
      assert Groundside.prompt(q) =~ "Cite exactly #{length(q["refs"])} "
    end
  end

  test "one valid location is insufficient for a two-part answer", %{cases: [q | _]} do
    path = "apps/spacenova/lib/spacenova/story/groundside.ex"
    seen = MapSet.new(["#{path}:12", "#{path}:17"])
    row = Groundside.grade(q, "ANSWER sol.groundside\nCITE #{path}:12", seen)
    assert row.correct
    assert row.matched == 1
    assert row.rejected_citations == []
    assert row.missing_groups == [[path, 17, 17]]
    refute row.passed
    assert Groundside.grade(q, "ANSWER sol.groundside\nCITE #{path}:17 #{path}:12", seen).passed
  end
end
