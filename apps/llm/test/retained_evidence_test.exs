defmodule Llm.RetainedEvidenceTest do
  use ExUnit.Case, async: true
  alias Llm.{Investigation, RetainedEvidence}
  alias Llm.Evaluation.Groundside

  defp state(question) do
    %{
      plan: [question],
      lines: %{},
      notes: [],
      recent: [],
      sources: [],
      checked: %{},
      memory: nil,
      evidence: SymbrellaCore.Evidence.new([question]),
      v6: true,
      retention: RetainedEvidence.new([question]),
      overlaps: 0,
      seen: MapSet.new(),
      stale: 0
    }
  end

  defp read(s, path, text, truncated \\ false) do
    page = %{
      path: path,
      start_line: 1,
      content: text,
      byte_size: byte_size(text),
      truncated: truncated
    }

    msg = %{role: "tool", content: Jason.encode!(%{ok: true, result: page})}
    Investigation.advance(s, [%{name: "editor_read_file"}], [%{role: "assistant"}, msg])
  end

  test "implementation and tests survive unrelated rounds in the rendered guide" do
    {files, cases} = Groundside.load!()

    for id <- ~w(groundside_008 groundside_010 groundside_015) do
      q = Enum.find(cases, &(&1["id"] == id))

      s =
        files
        |> Enum.sort()
        |> Enum.reduce(state(q["prompt"]), fn {path, text}, acc ->
          if String.contains?(path, "groundside"), do: read(acc, path, text), else: acc
        end)

      s =
        Enum.reduce(1..4, s, fn i, acc ->
          read(acc, "other#{i}.ex", "defmodule Other do\nend\n")
        end)

      assert length(s.recent) == 1
      assert s.checked == %{}
      [%{content: text}] = Investigation.guide([], ledger: s)
      guide = text |> String.trim() |> String.split("\n") |> List.last() |> Jason.decode!()
      retained = guide["retained_lines"]
      assert length(retained) <= 12
      assert byte_size(Jason.encode!(retained)) <= 2402

      for [path, first, last] <- q["refs"] do
        assert Enum.any?(retained, fn [p, n, _] -> path == p and n in first..last end),
               "Missing #{id} evidence at #{path}:#{first}"
      end
    end
  end

  test "same-size edit evicts old evidence and truncated tails cannot be retained" do
    s = state("Review transfer events") |> read("demo.ex", "def transfer(x), do: x\n")
    assert s.retention.selected != []
    edited = read(s, "demo.ex", "def replaced(x), do: x\n")
    refute Enum.any?(edited.retention.selected, fn [_, _, v] -> v =~ "transfer" end)
    cut = read(edited, "partial.ex", "def transfer(x)", true)
    refute Map.has_key?(cut.retention.rows, {"partial.ex", 1})
  end

  test "unseen rows and changed hashes cannot be selected" do
    store =
      RetainedEvidence.new(["Inspect order"])
      |> RetainedEvidence.admit("a.ex", [{"def order(x), do: x", 2}])

    assert RetainedEvidence.select(store, %{}).selected == []
    assert RetainedEvidence.select(store, %{{"a.ex", 2} => "other"}).selected == []
  end
end
