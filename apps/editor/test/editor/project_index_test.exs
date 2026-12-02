defmodule Editor.ProjectIndexTest do
  use Editor.DataCase, async: true

  import Ecto.Query

  alias Editor.ProjectIndex
  alias Editor.ProjectIndex.IndexedFile
  alias Editor.ProjectIndex.SourceChunk
  alias Editor.ProjectIndex.SourceReference

  @ledger ~S'''
  defmodule Fixture.Ledger do
    @moduledoc "Ledger."
    alias Fixture.Gen.Mod1

    @doc "Posts."
    @spec post(term(), integer(), keyword()) :: :ok | {:error, atom()}
    def post(ledger, amount, opts \\ [])

    def post(ledger, amount, _opts) when amount > 0 do
      Mod1.run(ledger)
    end

    def post(_ledger, _amount, _opts), do: {:error, :invalid}

    defp helper(x), do: x

    defmodule Entry do
      def build(a), do: a
    end
  end
  '''

  setup %{tmp_dir: root} do
    for i <- 1..250 do
      write(root, "lib/gen/mod_#{i}.ex", """
      defmodule Fixture.Gen.Mod#{i} do
        def run(x), do: x + #{i}
        def run(x, y), do: x + y
      end
      """)
    end

    write(root, "lib/ledger.ex", @ledger)
    write(root, "lib/broken.ex", "defmodule Broken do\n  def run(\n")
    write(root, "README.md", "# Fixture\n\nA fixture project.\n")
    write(root, "config/prod.secret.exs", "import Config\n")
    :ok
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp index!(root) do
    {:ok, result} = ProjectIndex.index_project(root, on_progress: fn _ -> :ok end)
    result
  end

  @tag :tmp_dir
  test "indexes every eligible file, well past 200", %{tmp_dir: root} do
    result = index!(root)

    assert result.status == "ready"
    assert result.eligible == 253
    assert result.skipped == [%{relative: "config/prod.secret.exs", reason: :secret}]

    {:ok, status} = ProjectIndex.status(root)
    assert status.status == "ready"
    assert status.indexed_files == 253
    assert status.failed_files == 0
    assert status.skipped_files == 1
    assert status.modules == 252
    # run/1 and run/2 in each generated module; post/3, helper/1, Entry.build/1.
    assert status.symbols == 250 * 2 + 3
    assert status.chunks > 250
    assert %DateTime{} = status.last_indexed_at
  end

  @tag :tmp_dir
  test "module lookup returns the exact declaration", %{tmp_dir: root} do
    index!(root)

    assert {:ok, [hit]} = ProjectIndex.find_module(root, "Fixture.Ledger")
    assert hit.path == "lib/ledger.ex"
    assert hit.line == 1
    assert hit.moduledoc == "Ledger."
    assert hit.file_status == "indexed"

    assert {:ok, [entry]} = ProjectIndex.find_module(root, "Fixture.Ledger.Entry")
    assert entry.line == 17

    assert {:ok, []} = ProjectIndex.find_module(root, "Fixture.Missing")
  end

  @tag :tmp_dir
  test "functions keep arity, callable arities, clauses, spec and lines", %{tmp_dir: root} do
    index!(root)

    assert {:ok, [post]} = ProjectIndex.find_symbols(root, "Fixture.Ledger", "post", 3)
    assert post.arities == [2, 3]
    assert post.spec =~ "@spec post(term(), integer(), keyword())"
    assert post.doc == "Posts."
    assert [%{"guard" => true}, %{"guard" => false}] = post.clauses
    assert {post.start_line, post.def_line, post.end_line} == {5, 7, 13}

    # Callable at arity 2 through the default.
    assert {:ok, [%{arity: 3}]} = ProjectIndex.find_symbols(root, "Fixture.Ledger", "post", 2)
    assert {:ok, []} = ProjectIndex.find_symbols(root, "Fixture.Ledger", "post", 1)

    # Same name in 250 modules, two arities each.
    assert {:ok, runs} = ProjectIndex.find_symbols(root, nil, "run", 2)
    assert length(runs) == 250

    assert {:ok, functions} = ProjectIndex.list_functions(root, "Fixture.Ledger")

    assert Enum.map(functions, &{&1.name, &1.arity, &1.visibility}) == [
             {"post", 3, "public"},
             {"helper", 1, "private"}
           ]
  end

  @tag :tmp_dir
  test "references and chunks are stored per file", %{tmp_dir: root} do
    index!(root)

    references =
      Repo.all(
        from r in SourceReference,
          where: r.to_module == "Fixture.Gen.Mod1" and r.to_function == "run",
          select: {r.from_module, r.from_function, r.to_arity, r.line}
      )

    assert references == [{"Fixture.Ledger", "post/3", 1, 10}]

    chunk =
      Repo.one(
        from c in SourceChunk, where: c.symbol == "post/3" and c.module == "Fixture.Ledger"
      )

    assert chunk.content =~ ~s(@doc "Posts.")
    assert chunk.strategy == "symbol"
    assert chunk.token_estimate > 0
  end

  @tag :tmp_dir
  test "source that does not parse is indexed with its diagnostics", %{tmp_dir: root} do
    index!(root)

    file = Repo.one!(from f in IndexedFile, where: f.path == "lib/broken.ex")
    assert file.status == "parse_error"
    assert [%{"kind" => "parse_error", "line" => line}] = file.diagnostics
    assert is_integer(line)
    assert Repo.exists?(from c in SourceChunk, where: c.file_id == ^file.id)

    # Nothing about it is invented.
    assert {:ok, []} = ProjectIndex.find_module(root, "Broken")
  end

  @tag :tmp_dir
  test "a rerun replaces changed files and drops deleted ones", %{tmp_dir: root} do
    index!(root)

    write(root, "lib/ledger.ex", "defmodule Fixture.Ledger do\n  def settle(x), do: x\nend\n")
    File.rm!(Path.join(root, "lib/gen/mod_250.ex"))
    index!(root)

    assert {:ok, []} = ProjectIndex.find_symbols(root, "Fixture.Ledger", "post", nil)

    assert {:ok, [%{def_line: 2}]} =
             ProjectIndex.find_symbols(root, "Fixture.Ledger", "settle", 1)

    assert {:ok, []} = ProjectIndex.find_module(root, "Fixture.Gen.Mod250")
    assert {:ok, []} = ProjectIndex.find_module(root, "Fixture.Ledger.Entry")

    {:ok, status} = ProjectIndex.status(root)
    assert status.indexed_files == 252
  end

  @tag :tmp_dir
  test "projects are isolated from one another", %{tmp_dir: root} do
    other = Path.join(root, "other_project")
    write(other, "lib/ledger.ex", "defmodule Fixture.Ledger do\n  def only_here, do: :ok\nend\n")

    index!(other)
    assert {:ok, [hit]} = ProjectIndex.find_module(other, "Fixture.Ledger")
    assert hit.path == "lib/ledger.ex"
    assert {:ok, [_]} = ProjectIndex.find_symbols(other, nil, "only_here", 0)

    # The outer root has not been indexed: no answers borrowed from the other.
    assert {:error, :not_indexed} = ProjectIndex.find_module(root, "Fixture.Ledger")

    ProjectIndex.delete_project(other)
    assert {:error, :not_indexed} = ProjectIndex.status(other)
    refute Repo.exists?(from f in IndexedFile, where: f.path == "lib/ledger.ex")
  end

  @tag :tmp_dir
  test "llm reads the index through the Llm.ProjectIndex behaviour", %{tmp_dir: root} do
    index!(root)

    assert Llm.ProjectIndex.store() == Editor.ProjectIndex

    assert {:ok, [%{path: "lib/ledger.ex"}]} =
             Llm.ProjectIndex.find_module(root, "Fixture.Ledger")

    assert {:ok, %{status: "ready"}} = Llm.ProjectIndex.status(root)
  end

  @tag :tmp_dir
  test "a file that is not UTF-8 is recorded, not analysed, and the run completes", %{
    tmp_dir: root
  } do
    File.write!(Path.join(root, "lib/fingerprint.json"), <<0xFF, 0xD8, 0xFF, 0x00, 0x10>>)

    result = index!(root)
    assert result.status == "ready"

    file = Repo.one!(from f in IndexedFile, where: f.path == "lib/fingerprint.json")
    assert file.status == "binary"
    refute Repo.exists?(from c in SourceChunk, where: c.file_id == ^file.id)
  end
end
