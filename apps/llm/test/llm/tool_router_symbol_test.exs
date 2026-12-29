defmodule Llm.ToolRouterSymbolTest do
  @moduledoc """
  The index-backed tools, exercised against a stub store so no Postgres is
  needed. `Llm.ProjectIndex` is a port -- whatever satisfies the callbacks is
  the index as far as the router is concerned.
  """

  use ExUnit.Case, async: false

  alias Llm.ToolRouter

  defmodule StubIndex do
    @moduledoc false
    @behaviour Llm.ProjectIndex

    @impl true
    def build_index(_root), do: {:error, :unavailable}

    @impl true
    def status(_root), do: {:error, :unavailable}

    @impl true
    def find_module(_root, _name), do: {:ok, []}

    @impl true
    def find_symbols(_root, module, name, arity) do
      {:ok,
       :persistent_term.get({__MODULE__, :symbols}, [])
       |> Enum.filter(fn symbol ->
         (is_nil(module) or symbol.module == module) and
           (is_nil(name) or symbol.name == name) and
           (is_nil(arity) or symbol.arity == arity)
       end)}
    end

    @impl true
    def list_functions(_root, module) do
      {:ok,
       :persistent_term.get({__MODULE__, :symbols}, [])
       |> Enum.filter(&(&1.module == module))}
    end

    @impl true
    def find_references(_root, module, function, arity) do
      {:ok,
       :persistent_term.get({__MODULE__, :references}, [])
       |> Enum.filter(fn reference ->
         reference.to_module == module and
           (is_nil(function) or reference.to_function == function) and
           (is_nil(arity) or reference.to_arity == arity)
       end)}
    end

    def put(symbols), do: :persistent_term.put({__MODULE__, :symbols}, symbols)

    def put_references(references),
      do: :persistent_term.put({__MODULE__, :references}, references)
  end

  @source """
  defmodule Sample do
    @moduledoc "sample"

    @doc "adds"
    @spec add(integer(), integer()) :: integer()
    def add(a, b) do
      a + b
    end

    @spec noop() :: :ok
    def noop, do: :ok
  end
  """

  setup do
    suffix = System.unique_integer([:positive, :monotonic])
    trusted = Path.join(System.tmp_dir!(), "llm-symbol-#{suffix}")
    File.mkdir_p!(Path.join(trusted, "lib"))
    File.write!(Path.join(trusted, "lib/sample.ex"), @source)

    previous_root = System.get_env("LLM_TOOL_WORKSPACE_ROOT")
    System.put_env("LLM_TOOL_WORKSPACE_ROOT", trusted)

    previous_store = Application.get_env(:llm, :project_index)
    Application.put_env(:llm, :project_index, StubIndex)

    # Paths are stored relative to the root, as Editor.ProjectIndex records them.
    StubIndex.put([
      %{
        module: "Sample",
        name: "add",
        arity: 2,
        arities: [2],
        kind: "def",
        visibility: "public",
        clauses: [],
        spec: "@spec add(integer(), integer()) :: integer()",
        doc: "adds",
        impl: nil,
        delegate_to: nil,
        path: "lib/sample.ex",
        start_line: 6,
        def_line: 6,
        end_line: 8
      },
      %{
        module: "Sample",
        name: "noop",
        arity: 0,
        arities: [0],
        kind: "def",
        visibility: "public",
        clauses: [],
        spec: "@spec noop() :: :ok",
        doc: nil,
        impl: nil,
        delegate_to: nil,
        path: "lib/sample.ex",
        start_line: 11,
        def_line: 11,
        end_line: 11
      }
    ])

    on_exit(fn ->
      if previous_root,
        do: System.put_env("LLM_TOOL_WORKSPACE_ROOT", previous_root),
        else: System.delete_env("LLM_TOOL_WORKSPACE_ROOT")

      if previous_store,
        do: Application.put_env(:llm, :project_index, previous_store),
        else: Application.delete_env(:llm, :project_index)

      :persistent_term.erase({StubIndex, :symbols})
      :persistent_term.erase({StubIndex, :references})
      File.rm_rf!(trusted)
    end)

    {:ok, root: trusted}
  end

  describe "editor_find_symbol" do
    test "returns contracts and line ranges without reading a file", %{root: root} do
      assert {:ok, result} =
               ToolRouter.call("editor_find_symbol", %{"root" => root, "name" => "add"})

      assert result.count == 1
      assert [symbol] = result.symbols
      assert symbol.module == "Sample"
      assert symbol.arity == 2
      assert symbol.spec == "@spec add(integer(), integer()) :: integer()"
      assert symbol.path == "lib/sample.ex"
      assert symbol.start_line == 6
      assert symbol.end_line == 8
      # The point of the tool: contracts, not bodies.
      refute Map.has_key?(symbol, :content)
    end

    test "module alone lists everything it defines", %{root: root} do
      assert {:ok, result} =
               ToolRouter.call("editor_find_symbol", %{"root" => root, "module" => "Sample"})

      assert result.count == 2
      assert Enum.map(result.symbols, & &1.name) == ["add", "noop"]
    end

    test "arity narrows a module listing", %{root: root} do
      assert {:ok, result} =
               ToolRouter.call("editor_find_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "arity" => 0
               })

      assert Enum.map(result.symbols, & &1.name) == ["noop"]
    end

    test "docs are left out unless asked for", %{root: root} do
      assert {:ok, without} =
               ToolRouter.call("editor_find_symbol", %{"root" => root, "name" => "add"})

      refute Map.has_key?(hd(without.symbols), :doc)

      assert {:ok, with_doc} =
               ToolRouter.call("editor_find_symbol", %{
                 "root" => root,
                 "name" => "add",
                 "include_doc" => true
               })

      assert hd(with_doc.symbols).doc == "adds"
    end

    test "name and module both missing is an argument error, not an empty result", %{root: root} do
      assert {:error, %{error: "missing_argument", argument: "name"}} =
               ToolRouter.call("editor_find_symbol", %{"root" => root})
    end

    test "points at text search when no index is configured", %{root: root} do
      Application.delete_env(:llm, :project_index)

      assert {:error, %{error: "index_unavailable", detail: detail}} =
               ToolRouter.call("editor_find_symbol", %{"root" => root, "name" => "add"})

      assert detail =~ "editor_search_text"
    end
  end

  describe "editor_find_references" do
    defp reference(attrs) do
      Map.merge(
        %{
          from_module: nil,
          from_function: nil,
          to_module: "Sample",
          to_function: nil,
          to_arity: nil,
          kind: "call",
          path: "lib/other.ex",
          line: 1
        },
        attrs
      )
    end

    test "answers who calls a function, with the caller and line", %{root: root} do
      StubIndex.put_references([
        reference(%{
          from_module: "Caller",
          from_function: "run",
          to_function: "add",
          to_arity: 2,
          line: 12
        }),
        reference(%{from_module: "Other", to_function: "noop", to_arity: 0, line: 3})
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{
                 "root" => root,
                 "module" => "Sample",
                 "function" => "add"
               })

      assert result.count == 1
      assert [hit] = result.references
      assert hit.from == "Caller.run"
      assert hit.at == "lib/other.ex:12"
    end

    test "module alone returns every reference to it", %{root: root} do
      StubIndex.put_references([
        reference(%{to_function: "add", to_arity: 2}),
        reference(%{kind: "alias"}),
        reference(%{kind: "import"})
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})

      assert result.count == 3
      assert result.kinds == %{"call" => 1, "alias" => 1, "import" => 1}
    end

    test "kind narrows to one sort of reference", %{root: root} do
      StubIndex.put_references([
        reference(%{kind: "call", to_function: "add"}),
        reference(%{kind: "alias"})
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{
                 "root" => root,
                 "module" => "Sample",
                 "kind" => "alias"
               })

      assert result.count == 1
      assert hd(result.references).kind == "alias"
    end

    test "each reference carries the line of code, so no file read is needed", %{root: root} do
      StubIndex.put_references([
        reference(%{
          from_module: "Sample",
          from_function: "add",
          to_function: "add",
          to_arity: 2,
          path: "lib/sample.ex",
          line: 7
        })
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{
                 "root" => root,
                 "module" => "Sample",
                 "function" => "add"
               })

      assert [hit] = result.references
      assert hit.source == "a + b"
      refute result.source_omitted
    end

    test "past the cap the source is dropped and says how to narrow", %{root: root} do
      StubIndex.put_references(
        for line <- 1..41 do
          reference(%{from_module: "Caller#{line}", path: "lib/sample.ex", line: line})
        end
      )

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})

      assert result.count == 41
      assert result.source_omitted =~ "narrow with function, arity or kind"
      refute Enum.any?(result.references, &Map.has_key?(&1, :source))
    end

    test "at the cap the source is still included", %{root: root} do
      StubIndex.put_references(
        for line <- 1..40 do
          reference(%{from_module: "Caller#{line}", path: "lib/sample.ex", line: line})
        end
      )

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})

      refute result.source_omitted
      assert Enum.any?(result.references, &Map.has_key?(&1, :source))
    end

    test "include_source false leaves the source out", %{root: root} do
      StubIndex.put_references([
        reference(%{from_module: "Sample", path: "lib/sample.ex", line: 7})
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{
                 "root" => root,
                 "module" => "Sample",
                 "include_source" => false
               })

      refute Map.has_key?(hd(result.references), :source)
    end

    test "a reference whose file cannot be read still lists the reference", %{root: root} do
      StubIndex.put_references([
        reference(%{from_module: "Gone", path: "lib/deleted.ex", line: 3})
      ])

      assert {:ok, result} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})

      assert [hit] = result.references
      assert hit.at == "lib/deleted.ex:3"
      refute Map.has_key?(hit, :source)
    end

    test "no references is an empty answer, not an error", %{root: root} do
      StubIndex.put_references([])

      assert {:ok, %{count: 0, references: []}} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})
    end

    test "points at text search when no index is configured", %{root: root} do
      Application.delete_env(:llm, :project_index)

      assert {:error, %{error: "index_unavailable", detail: detail}} =
               ToolRouter.call("editor_find_references", %{"root" => root, "module" => "Sample"})

      assert detail =~ "editor_search_text"
    end

    # optional_boolean/3 used `Map.get(args, key) || Map.get(args, atom)`,
    # which cannot see false. editor_list_files and editor_search_text both
    # default :recursive to true, so a request for one level walked the whole
    # tree instead.
    test "an explicit false is honoured, not read as the default", %{root: root} do
      nested = Path.join(root, "lib/deep")
      File.mkdir_p!(nested)
      File.write!(Path.join(nested, "buried.ex"), "defmodule Buried do\nend\n")

      assert {:ok, shallow} =
               ToolRouter.call("editor_list_files", %{
                 "root" => root,
                 "path" => "lib",
                 "recursive" => false
               })

      refute Enum.any?(shallow.files, &String.contains?(&1.path, "buried.ex"))

      assert {:ok, deep} =
               ToolRouter.call("editor_list_files", %{
                 "root" => root,
                 "path" => "lib",
                 "recursive" => true
               })

      assert Enum.any?(deep.files, &String.contains?(&1.path, "buried.ex"))
    end
  end

  describe "editor_read_symbol" do
    test "reads just that function's lines", %{root: root} do
      assert {:ok, result} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add"
               })

      assert result.start_line == 6
      assert result.end_line == 8
      assert result.path == "lib/sample.ex"
      assert result.content =~ "def add(a, b) do"
      assert result.content =~ "a + b"
      # The neighbouring function is not in range.
      refute result.content =~ "def noop"
    end

    test "context_lines widens the range for a nearby doc and spec", %{root: root} do
      assert {:ok, result} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add",
                 "context_lines" => 2
               })

      assert result.start_line == 4
      assert result.content =~ "@doc \"adds\""
      assert result.content =~ "@spec add"
    end

    test "an unknown symbol says so instead of reading something else", %{root: root} do
      assert {:error, %{error: "symbol_not_found"}} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "missing"
               })
    end

    test "several definitions come back as candidates to choose from", %{root: root} do
      StubIndex.put([
        %{
          module: "Sample",
          name: "add",
          arity: 2,
          arities: [2],
          kind: "def",
          visibility: "public",
          clauses: [],
          spec: nil,
          doc: nil,
          impl: nil,
          delegate_to: nil,
          path: "lib/sample.ex",
          start_line: 6,
          def_line: 6,
          end_line: 8
        },
        %{
          module: "Sample",
          name: "add",
          arity: 3,
          arities: [3],
          kind: "def",
          visibility: "public",
          clauses: [],
          spec: nil,
          doc: nil,
          impl: nil,
          delegate_to: nil,
          path: "lib/sample.ex",
          start_line: 11,
          def_line: 11,
          end_line: 11
        }
      ])

      assert {:error, %{error: "ambiguous_symbol", candidates: candidates}} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add"
               })

      assert Enum.map(candidates, & &1.arity) == [2, 3]

      assert {:ok, result} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add",
                 "arity" => 3
               })

      assert result.arity == 3
    end

    test "an index row with no line range is reported, not guessed at", %{root: root} do
      StubIndex.put([
        %{
          module: "Sample",
          name: "add",
          arity: 2,
          arities: [2],
          kind: "defdelegate",
          visibility: "public",
          clauses: [],
          spec: nil,
          doc: nil,
          impl: nil,
          delegate_to: "Other.add/2",
          path: "lib/sample.ex",
          start_line: nil,
          def_line: nil,
          end_line: nil
        }
      ])

      assert {:error, %{error: "no_line_range"}} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add"
               })
    end

    test "the result survives paging, which rebuilds it with %{result | ...}", %{root: root} do
      # Llm.ToolLoop.Page.shorten/4 rebuilds a content result with the update
      # syntax, so every key it writes must already be present. A result
      # missing them raised KeyError from inside Page.encode/3 -- outside the
      # tool loop's rescue -- and killed the whole agent run.
      assert {:ok, result} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add"
               })

      for key <- [:content, :start_line, :end_line, :next_line, :returned_bytes, :truncated] do
        assert Map.has_key?(result, key), "paging needs #{inspect(key)} to exist"
      end

      encoded = Llm.ToolLoop.Page.encode(%{ok: true, result: result}, 120, "editor_read_symbol")

      assert is_binary(encoded)
      assert String.length(encoded) <= 400
    end

    test "a path escaping the workspace root is refused", %{root: root} do
      StubIndex.put([
        %{
          module: "Sample",
          name: "add",
          arity: 2,
          arities: [2],
          kind: "def",
          visibility: "public",
          clauses: [],
          spec: nil,
          doc: nil,
          impl: nil,
          delegate_to: nil,
          path: "../outside.ex",
          start_line: 1,
          def_line: 1,
          end_line: 2
        }
      ])

      assert {:error, _reason} =
               ToolRouter.call("editor_read_symbol", %{
                 "root" => root,
                 "module" => "Sample",
                 "name" => "add"
               })
    end
  end
end
