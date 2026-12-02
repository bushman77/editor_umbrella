defmodule Editor.ProjectIndex.SunRacerTest do
  @moduledoc """
  Indexes a real SunRacer checkout, read-only, and checks facts the
  regression questions depend on. Excluded by default:

      SUNRACER_PATH=/path/to/sunracer mix test --include sunracer
  """
  use Editor.DataCase, async: false

  import Ecto.Query

  alias Editor.ProjectIndex
  alias Editor.ProjectIndex.IndexedFile
  alias Editor.ProjectIndex.SourceReference

  @moduletag :sunracer
  @moduletag timeout: 300_000

  setup do
    case System.get_env("SUNRACER_PATH") do
      nil -> flunk("set SUNRACER_PATH to a SunRacer checkout")
      root -> %{root: Path.expand(root)}
    end
  end

  test "SunRacer indexes completely, with the facts the docking questions need", %{root: root} do
    {:ok, result} = ProjectIndex.index_project(root, on_progress: fn _ -> :ok end)
    assert result.status == "ready"
    assert result.failed == 0

    elixir_files =
      Repo.aggregate(from(f in IndexedFile, where: f.language == "elixir"), :count)

    assert elixir_files == 294

    # 001: ten unique public functions in Core.Universe.Stations, all with specs.
    {:ok, functions} = ProjectIndex.list_functions(root, "Core.Universe.Stations")
    public = Enum.filter(functions, &(&1.visibility == "public"))
    assert length(public) == 10
    assert Enum.all?(public, &is_binary(&1.spec))

    # 003: ForwardBaseDocking exists, and MapServer delegates the automatic
    # check to auto_ready?/2.
    assert {:ok, [fbd]} = ProjectIndex.find_module(root, "Core.World.ForwardBaseDocking")
    assert fbd.path == "apps/core/lib/core/world/forward_base_docking.ex"

    assert {:ok, [auto]} =
             ProjectIndex.find_symbols(root, "Core.World.ForwardBaseDocking", "auto_ready?", 2)

    assert {auto.start_line, auto.end_line} == {109, 120}

    calls =
      Repo.all(
        from r in SourceReference,
          where:
            r.from_module == "Core.World.MapServer" and
              r.to_module == "Core.World.ForwardBaseDocking" and r.to_function == "auto_ready?",
          select: {r.to_arity, r.line}
      )

    assert calls == [{2, 1393}]
  end
end
