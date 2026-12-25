defmodule Llm.Memory.JournalTest do
  @moduledoc """
  Exercises the journal against its own DETS file. It had no tests because the
  path was hardcoded to the developer's real journal and any test would have
  clobbered it.
  """

  use ExUnit.Case, async: false

  alias Llm.Memory.{Episode, Journal}

  setup do
    unique = System.unique_integer([:positive, :monotonic])
    path = Path.join(System.tmp_dir!(), "journal_test_#{unique}.dets")
    table = :"journal_test_#{unique}"
    name = :"journal_srv_#{unique}"

    on_exit(fn ->
      File.rm(path)
    end)

    {:ok, path: path, table: table, name: name}
  end

  defp start(%{path: path, table: table, name: name}, extra \\ []) do
    start_supervised!(
      {Journal, [path: path, table: table, name: name] ++ extra},
      id: name
    )
  end

  defp episode(attrs) do
    struct!(
      %Episode{
        id: "ep-#{System.unique_integer([:positive])}",
        workspace_root: "/work/a",
        objective: "explain the budget allocation",
        outcome: :answered,
        recorded_at: DateTime.utc_now()
      },
      attrs
    )
  end

  describe "record and recall" do
    test "recalls an episode of the same workspace", ctx do
      pid = start(ctx)

      :ok = GenServer.call(pid, {:record, episode(%{objective: "budget allocation shares"})})

      assert [found] = GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})
      assert found.objective == "budget allocation shares"
    end

    test "another workspace's episodes are not recalled", ctx do
      pid = start(ctx)

      :ok = GenServer.call(pid, {:record, episode(%{workspace_root: "/work/b"})})

      assert GenServer.call(pid, {:recall, "/work/a", "budget allocation", []}) == []
      assert [_] = GenServer.call(pid, {:recall, "/work/b", "budget allocation", []})
    end

    test "keying by root means a crowded journal does not slow one project", ctx do
      pid = start(ctx)

      for n <- 1..50 do
        :ok = GenServer.call(pid, {:record, episode(%{workspace_root: "/work/other#{n}"})})
      end

      :ok = GenServer.call(pid, {:record, episode(%{objective: "budget allocation shares"})})

      assert [found] = GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})
      assert found.workspace_root == "/work/a"
    end

    test "limit caps how many come back", ctx do
      pid = start(ctx)

      for n <- 1..6 do
        :ok = GenServer.call(pid, {:record, episode(%{objective: "budget allocation #{n}"})})
      end

      assert length(GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})) == 5
      assert length(GenServer.call(pid, {:recall, "/work/a", "budget allocation", limit: 2})) == 2
    end

    test "survives a restart", ctx do
      pid = start(ctx)
      :ok = GenServer.call(pid, {:record, episode(%{objective: "budget allocation shares"})})
      :ok = GenServer.call(pid, :sync)
      stop_supervised!(ctx.name)

      pid = start(ctx)
      assert [_] = GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})
    end
  end

  describe "legacy rows" do
    test "rows keyed by id alone are migrated, not stranded", ctx do
      # Write a row the old way, before the key carried the workspace root.
      {:ok, table} =
        :dets.open_file(ctx.table, file: String.to_charlist(ctx.path), repair: true)

      legacy = episode(%{id: "legacy-1", objective: "budget allocation shares"})
      :dets.insert(table, {legacy.id, legacy})
      :dets.sync(table)
      :dets.close(table)

      pid = start(ctx)

      assert [found] = GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})
      assert found.id == "legacy-1"
    end

    test "a row that is not an episode is discarded rather than crashing boot", ctx do
      {:ok, table} =
        :dets.open_file(ctx.table, file: String.to_charlist(ctx.path), repair: true)

      :dets.insert(table, {"junk", %{not: "an episode"}})
      :dets.sync(table)
      :dets.close(table)

      pid = start(ctx)

      assert GenServer.call(pid, {:recall, "/work/a", "anything", []}) == []
    end
  end

  describe "pruning" do
    test "episodes past the age bound are dropped on boot", ctx do
      {:ok, table} =
        :dets.open_file(ctx.table, file: String.to_charlist(ctx.path), repair: true)

      old =
        episode(%{
          objective: "budget allocation shares",
          recorded_at: DateTime.add(DateTime.utc_now(), -200 * 86_400, :second)
        })

      recent = episode(%{objective: "budget allocation today"})

      :dets.insert(table, {{old.workspace_root, old.id}, old})
      :dets.insert(table, {{recent.workspace_root, recent.id}, recent})
      :dets.sync(table)
      :dets.close(table)

      pid = start(ctx)

      assert [found] = GenServer.call(pid, {:recall, "/work/a", "budget allocation", []})
      assert found.id == recent.id
    end
  end

  describe "degraded mode" do
    test "an unopenable file leaves memory unavailable rather than failing the app", ctx do
      # A directory where the DETS file should be: open_file cannot succeed.
      File.mkdir_p!(ctx.path)
      on_exit(fn -> File.rm_rf(ctx.path) end)

      pid = start(ctx)

      assert {:error, {:store_unavailable, _reason}} =
               GenServer.call(pid, {:record, episode(%{})})
    end
  end
end
