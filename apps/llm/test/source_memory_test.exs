defmodule Llm.SourceMemoryTest do
  use ExUnit.Case, async: false
  alias Llm.SourceMemory
  alias SymbrellaCore.{WorkingMemory, Scoring}

  setup do
    dir = Path.join(System.tmp_dir!(), "symbrella-#{System.unique_integer([:positive])}")
    root = Path.join(dir, "project")
    cache = Path.join(dir, "cache")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{root: root, cache: cache}
  end

  defp recall(root, cache, question) do
    Llm.ToolRouter.with_workspace_root(root, fn ->
      SourceMemory.open(root, question, cache)
    end)
  end

  test "Symbrella merges identical identities, decays by half and trims" do
    x = WorkingMemory.normalize(%{id: :one, score: 0.8}, 0)
    y = WorkingMemory.normalize(%{id: :one, score: 0.5}, 1)
    assert [item] = WorkingMemory.upsert([x], y, %{merge_duplicates?: true})
    assert item.activation == 0.8
    assert [faded] = WorkingMemory.decay([item], 6, 5)
    assert_in_delta faded.activation, 0.4, 0.0001
    assert WorkingMemory.trim([item, faded], 1) == [item]
  end

  test "recency cannot turn zero overlap into a hit" do
    a = MapSet.new(["flight", "story"])
    b = MapSet.new(["flight"])
    assert Scoring.jaccard(a, b) == 0.5
    assert Scoring.recency_factor(10, 10) == 0.5
    assert Scoring.relevance_first_score(0.0, 1.0, 0.45) == 0.0
  end

  test "bounded memory replaces an edited line and preserves relevant code", ctx do
    m = recall(ctx.root, ctx.cache, "flight")
    m = SourceMemory.admit(m, "flight.ex", 1, "def flight, do: :old")
    m = SourceMemory.admit(m, "flight.ex", 1, "def flight, do: :new")

    m =
      Enum.reduce(2..200, m, fn n, state ->
        SourceMemory.admit(state, "other.ex", n, "def helper_#{n}(), do: :ok")
      end)

    assert length(m.items) == 96
    assert length(SourceMemory.excerpts(m)) == 20
    assert ["flight.ex", 1, "def flight, do: :new"] in SourceMemory.excerpts(m)
  end

  test "a fresh run recalls only unchanged source and keeps code out of the index", ctx do
    path = Path.join(ctx.root, "flight.ex")
    line = "def launch, do: :private_marker"
    File.write!(path, "# heading\n  #{line}\n")
    m = recall(ctx.root, ctx.cache, "flight")
    assert m.recalled == []
    assert :ok = SourceMemory.save(SourceMemory.admit(m, "flight.ex", 2, line))
    refute File.read!(m.file) =~ "private_marker"
    assert [{"flight.ex", 2, ^line}] = recall(ctx.root, ctx.cache, "flight").recalled
    assert recall(ctx.root, ctx.cache, "unrelated").recalled == []
    File.write!(path, "# heading\n  def launch, do: :different\n")
    assert recall(ctx.root, ctx.cache, "flight").recalled == []
    File.rm!(path)
    assert recall(ctx.root, ctx.cache, "flight").recalled == []
  end

  test "workspace separation and corrupt cache fallback", ctx do
    m = recall(ctx.root, ctx.cache, "flight")
    other = Path.join(ctx.root, "other")
    File.mkdir_p!(other)
    refute m.file == recall(other, ctx.cache, "flight").file
    File.mkdir_p!(ctx.cache)
    File.write!(m.file, "invalid")
    assert recall(ctx.root, ctx.cache, "flight").recalled == []
  end

  test "a unique suffix resolves but a partially observed range does not" do
    lines = %{{"lib/story.ex", 1} => "x", {"lib/story.ex", 2} => "y"}
    opts = [ledger: %{memory: %{items: []}, lines: lines}]
    assert {:ok, "story.ex:1-2"} = Llm.Investigation.audit({:ok, "story.ex:1-2"}, opts)
    assert {:ok, answer} = Llm.Investigation.audit({:ok, "story.ex:1-3"}, opts)
    assert answer =~ "(unread)"
  end

  test "ambiguous basenames never select an arbitrary file" do
    lines = %{{"a/story.ex", 1} => "x", {"b/story.ex", 1} => "y"}
    opts = [ledger: %{memory: %{items: []}, lines: lines}]
    assert {:ok, answer} = Llm.Investigation.audit({:ok, "story.ex:1"}, opts)
    assert answer =~ "(ambiguous)"
    assert {:ok, "a/story.ex:1"} = Llm.Investigation.audit({:ok, "a/story.ex:1"}, opts)
  end
end
