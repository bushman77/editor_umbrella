defmodule Llm.SourceOutlineTest do
  use ExUnit.Case, async: false

  alias Llm.ToolRouter

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "source-outline-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "Python outlines include enclosing scope and full declaration ranges", %{root: root} do
    File.write!(Path.join(root, "analyzer.py"), """
    from math import sqrt

    class Analyzer:
        def score(self, value):
            return sqrt(value)

    def parse(value):
        return Analyzer().score(value)
    """)

    assert {:ok, result} =
             ToolRouter.with_workspace_root(root, fn ->
               ToolRouter.call("editor_source_outline", %{
                 "root" => root,
                 "path" => "analyzer.py"
               })
             end)

    assert result.parser == "python-ast"

    assert Enum.any?(result.symbols, fn symbol ->
             symbol.kind == "FunctionDef" and symbol.name == "score" and
               symbol.scope == "Analyzer" and symbol.qualified_name == "Analyzer.score" and
               symbol.line == 4 and symbol.end_line == 5
           end)

    assert Enum.any?(result.symbols, fn symbol ->
             symbol.kind == "call" and symbol.name == "sqrt" and
               symbol.scope == "Analyzer.score" and symbol.qualified_name == "Analyzer.score.sqrt"
           end)

    assert Enum.any?(result.symbols, fn symbol ->
             symbol.kind == "import" and symbol.name == "sqrt" and symbol.imported_from == "math"
           end)
  end
end
