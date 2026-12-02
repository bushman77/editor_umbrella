defmodule Llm.SourceAnalysisTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Llm.SourceAnalysis

  defp analyze(source), do: SourceAnalysis.analyze(source)

  defp unresolved(analysis) do
    for %{kind: :unresolved_module} = diagnostic <- analysis.diagnostics, do: diagnostic
  end

  describe "the directives from the SunRacer crash" do
    # `alias __MODULE__.Child` at line 9 raised Protocol.UndefinedError
    # (String.Chars for {:__MODULE__, [line: 9], nil}) and crashed the LiveView.
    @source """
    defmodule Core.Universe.Hub do
      alias Core.Universe.Stations
      alias Core.{World, Universe}
      use __MODULE__.Behaviour
      require __MODULE__.Macros

      defdelegate run(), to: __MODULE__.Worker

      alias __MODULE__.Child

      def dock(ship), do: Child.attach(Stations.nearest(ship))
    end
    """

    test "every reference resolves to a full module name" do
      analysis = analyze(@source)

      assert analysis.defined_modules == ["Core.Universe.Hub"]

      for name <- [
            "Core.Universe.Stations",
            "Core.World",
            "Core.Universe",
            "Core.Universe.Hub.Behaviour",
            "Core.Universe.Hub.Macros",
            "Core.Universe.Hub.Worker",
            "Core.Universe.Hub.Child"
          ] do
        assert name in analysis.referenced_modules, "missing #{name}"
      end

      assert Enum.all?(analysis.referenced_modules, &is_binary/1)
      assert analysis.public_functions == ["run", "dock"]
      assert analysis.diagnostics == []
    end

    test "calls through an alias resolve to the aliased module" do
      calls = analyze(@source).remote_calls

      assert %{module: "Core.Universe.Hub.Child", function: "attach"} in calls
      assert %{module: "Core.Universe.Stations", function: "nearest"} in calls
    end

    test "ContextBuilder.analyze_file keeps its contract on this source" do
      analysis = Llm.ContextBuilder.analyze_file(@source)

      assert analysis.defined_modules == ["Core.Universe.Hub"]
      assert "Core.Universe.Hub.Child" in analysis.referenced_modules
      assert "run" in analysis.public_functions
    end
  end

  describe "each directive on its own" do
    test "alias Core.Universe.Stations" do
      assert analyze("alias Core.Universe.Stations").referenced_modules == [
               "Core.Universe.Stations"
             ]
    end

    test "grouped alias Core.{World, Universe} registers both short names" do
      analysis =
        analyze("""
        defmodule M do
          alias Core.{World, Universe}
          def f, do: {World.size(), Universe.age()}
        end
        """)

      assert %{module: "Core.World", function: "size"} in analysis.remote_calls
      assert %{module: "Core.Universe", function: "age"} in analysis.remote_calls
    end

    test "grouped require and import" do
      analysis = analyze("require Core.{A, B}\nimport Core.{C}")
      assert analysis.referenced_modules == ["Core.A", "Core.B", "Core.C"]
    end

    test "alias with as: and the Elixir. prefix" do
      analysis =
        analyze("""
        defmodule M do
          alias Elixir.Core.Ledger, as: L
          def f, do: L.post()
        end
        """)

      assert "Core.Ledger" in analysis.referenced_modules
      assert %{module: "Core.Ledger", function: "post"} in analysis.remote_calls
    end

    test "use, import and require with __MODULE__" do
      analysis =
        analyze("""
        defmodule App.Web do
          use __MODULE__.Behaviour
          import __MODULE__.Helpers
          require __MODULE__.Macros
        end
        """)

      assert analysis.referenced_modules == [
               "App.Web.Behaviour",
               "App.Web.Helpers",
               "App.Web.Macros"
             ]
    end

    test "defdelegate to __MODULE__.Worker" do
      analysis =
        analyze("""
        defmodule Jobs do
          defdelegate run(), to: __MODULE__.Worker
        end
        """)

      assert analysis.referenced_modules == ["Jobs.Worker"]
      assert analysis.public_functions == ["run"]
    end
  end

  describe "nested module scope" do
    @nested """
    defmodule Outer do
      alias Shared.Config

      defmodule Inner do
        alias __MODULE__.Part
        def go, do: {Part.run(), Config.get()}
      end

      defmodule Deep.Leaf do
        def name, do: __MODULE__
      end

      defmodule __MODULE__.Sibling do
      end

      def call, do: {Inner.go(), __MODULE__.call(), Deep.Leaf.name()}
    end
    """

    test "nested modules are qualified by their parent" do
      assert analyze(@nested).defined_modules == [
               "Outer",
               "Outer.Inner",
               "Outer.Deep.Leaf",
               "Outer.Sibling"
             ]
    end

    test "__MODULE__ means the innermost module and outer aliases are inherited" do
      calls = analyze(@nested).remote_calls

      assert %{module: "Outer.Inner.Part", function: "run"} in calls
      assert %{module: "Shared.Config", function: "get"} in calls
    end

    test "a nested module's short name is an alias in its parent" do
      calls = analyze(@nested).remote_calls

      assert %{module: "Outer.Inner", function: "go"} in calls
      assert %{module: "Outer", function: "call"} in calls
      assert %{module: "Outer.Deep.Leaf", function: "name"} in calls
    end

    test "aliases inside a function do not leak to the next one" do
      analysis =
        analyze("""
        defmodule M do
          def a do
            alias Far.Away
            Away.x()
          end

          def b, do: Away.y()
        end
        """)

      assert %{module: "Far.Away", function: "x"} in analysis.remote_calls
      refute Enum.any?(analysis.remote_calls, &(&1.function == "y"))
    end

    test "a function named alias is not an alias directive" do
      analysis =
        analyze("""
        defmodule M do
          def alias(name), do: name
        end
        """)

      assert analysis.public_functions == ["alias"]
      assert analysis.diagnostics == []
    end
  end

  describe "references that cannot be resolved" do
    test "a variable or unquote in an alias is reported, not guessed" do
      analysis =
        analyze("""
        defmodule M do
          alias mod.Child
          alias unquote(target).Child
          def f(mod), do: mod.Thing.run()
        end
        """)

      assert analysis.defined_modules == ["M"]
      refute Enum.any?(analysis.referenced_modules, &String.contains?(&1, "Child"))

      assert [%{line: 2}, %{line: 3} | _] = unresolved(analysis)
      assert Enum.all?(unresolved(analysis), &(&1.message =~ "dynamic"))
    end

    test "__MODULE__ outside a module is reported" do
      analysis = analyze("alias __MODULE__.Child")

      assert analysis.referenced_modules == []
      assert [%{line: 1, message: message}] = unresolved(analysis)
      assert message =~ "outside any module"
    end

    test "__MODULE__ inside quote means the caller, so it is not resolved" do
      analysis =
        analyze("""
        defmodule Lib do
          defmacro __using__(_opts) do
            quote do
              alias __MODULE__.State
              @lib unquote(__MODULE__).Config
            end
          end
        end
        """)

      refute "Lib.State" in analysis.referenced_modules
      messages = Enum.map(unresolved(analysis), & &1.message)
      assert Enum.any?(messages, &(&1 =~ "inside quote"))
      # `unquote(...)` in an alias is only known at expansion: reported too.
      assert Enum.any?(messages, &(&1 =~ "dynamic"))
    end
  end

  describe "malformed or incomplete source" do
    test "incomplete source gives an empty analysis and a parse diagnostic" do
      analysis =
        analyze("""
        defmodule Half do
          alias __MODULE__.Child
          def run(
        """)

      assert analysis.defined_modules == []
      assert [%{kind: :parse_error, line: line, message: message}] = analysis.diagnostics
      assert is_integer(line)
      assert message != ""
    end

    test "empty and non-Elixir text never raise" do
      assert analyze("").diagnostics == []
      assert analyze("{\"json\": true}").defined_modules == []
      assert [%{kind: :parse_error}] = analyze("<div>{@x</div>").diagnostics
    end

    test "an AST the walker does not expect is reported and logged, not raised" do
      log =
        capture_log(fn ->
          # An improper list cannot come from the parser; it stands in for any
          # shape the walker gets wrong.
          analysis = SourceAnalysis.analyze_ast({:__block__, [], [1 | 2]})
          assert [%{kind: :analysis_failed}] = analysis.diagnostics
        end)

      assert log =~ "Source analysis failed"
    end
  end

  describe "module_name/2" do
    test "resolves through the scope it is given" do
      scope = %{SourceAnalysis.new_scope() | module: "A.B", aliases: %{"S" => "X.Y.S"}}

      assert SourceAnalysis.module_name({:__aliases__, [], [:S, :T]}, scope) == {:ok, "X.Y.S.T"}

      assert SourceAnalysis.module_name(
               {:__aliases__, [], [{:__MODULE__, [], nil}, :C]},
               scope
             ) == {:ok, "A.B.C"}

      assert SourceAnalysis.module_name(:ets, scope) == :ignore
      assert SourceAnalysis.module_name(Core.World, scope) == {:ok, "Core.World"}
      assert {:unresolved, _} = SourceAnalysis.module_name({:mod, [], nil}, scope)
    end
  end

  describe "ProjectMemory.Builder" do
    @tag :tmp_dir
    test "indexes a file that uses __MODULE__ aliases", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "hub.ex")

      File.write!(path, """
      defmodule Core.Hub do
        alias __MODULE__.Child
        def run, do: Child.go()
      end
      """)

      assert {:ok, %{summary: summary}} = Llm.ProjectMemory.Builder.build_file(tmp_dir, path)
      assert summary.module_names == ["Core.Hub"]
      assert summary.symbols == ["run"]
    end

    @tag :tmp_dir
    test "indexes an incomplete file without raising", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "half.ex")
      File.write!(path, "defmodule Half do\n  alias __MODULE__.Child\n  def run(\n")

      assert {:ok, %{summary: summary}} = Llm.ProjectMemory.Builder.build_file(tmp_dir, path)
      assert summary.module_names == []
    end
  end
end
