defmodule Llm.SourceAnalysisStructureTest do
  use ExUnit.Case, async: false

  alias Llm.SourceAnalysis

  @source ~S'''
  defmodule Core.Ledger do
    @moduledoc """
    Credits and debits.
    """
    @behaviour Core.Store

    use GenServer

    alias Core.Ledger.Entry

    defstruct [:id, balance: 0]

    @type amount :: non_neg_integer()
    @typep row(t) :: {t, amount()}

    @callback post(term()) :: :ok

    @doc """
    Posts an entry.
    """
    @spec post(t :: term(), amount(), keyword()) ::
            :ok | {:error, atom()}
    def post(ledger, amount, opts \\ [])

    def post(%__MODULE__{} = ledger, amount, opts) when amount > 0 do
      ledger
      |> Entry.build(amount)
      |> persist(opts)
    end

    def post(_ledger, _amount, _opts), do: {:error, :invalid}

    @doc false
    def hidden, do: :ok

    @impl true
    def init(state), do: {:ok, state}

    defdelegate totals(ledger), to: Core.Ledger.Report, as: :sum

    defmacro audited(do: block), do: block

    defguard is_amount(x) when is_integer(x) and x >= 0

    defp persist(entry, opts) do
      Enum.map([entry], &Entry.store/1)
      Keyword.get(opts, :sink, &persist/2)
    end

    defmodule Entry do
      def build(ledger, amount), do: {ledger, amount}

      def store(entry) do
        entry
      end
    end
  end
  '''

  setup_all do
    %{analysis: SourceAnalysis.analyze(@source)}
  end

  defp symbol(analysis, module, name, arity) do
    Enum.find(analysis.symbols, &(&1.module == module and &1.name == name and &1.arity == arity))
  end

  test "functions carry name, arity, callable arities, visibility and kind", %{analysis: a} do
    post = symbol(a, "Core.Ledger", "post", 3)

    assert post.arities == [2, 3]
    assert post.kind == "def"
    assert post.visibility == "public"
    assert symbol(a, "Core.Ledger", "persist", 2).visibility == "private"
    assert symbol(a, "Core.Ledger", "audited", 1).kind == "defmacro"
    assert symbol(a, "Core.Ledger", "is_amount", 1).kind == "defguard"
  end

  test "multiple clauses and guards are kept in order", %{analysis: a} do
    post = symbol(a, "Core.Ledger", "post", 3)

    assert [%{guard: true, head: first}, %{guard: false, head: second}] = post.clauses
    assert first =~ "when amount > 0"
    assert second =~ "def post(_ledger, _amount, _opts)"
  end

  test "specs, docs and @impl attach to the right function", %{analysis: a} do
    post = symbol(a, "Core.Ledger", "post", 3)

    assert post.spec =~ "@spec post(t :: term(), amount(), keyword()) ::"
    assert post.spec =~ ":ok | {:error, atom()}"
    assert post.doc =~ "Posts an entry."
    assert symbol(a, "Core.Ledger", "hidden", 0).doc == false
    assert symbol(a, "Core.Ledger", "init", 1).impl == true
    assert symbol(a, "Core.Ledger", "persist", 2).doc == nil
  end

  test "line ranges cover docs through the last clause", %{analysis: a} do
    lines = String.split(@source, "\n")
    post = symbol(a, "Core.Ledger", "post", 3)

    assert Enum.at(lines, post.start_line - 1) =~ ~s(@doc """)
    assert Enum.at(lines, post.def_line - 1) =~ "def post(ledger, amount, opts \\\\ [])"
    assert Enum.at(lines, post.end_line - 1) =~ "def post(_ledger, _amount, _opts)"
  end

  test "delegates record their target", %{analysis: a} do
    totals = symbol(a, "Core.Ledger", "totals", 1)

    assert totals.kind == "defdelegate"
    assert totals.delegate_to == "Core.Ledger.Report.sum"

    assert Enum.any?(
             a.references,
             &(&1.kind == "delegate" and &1.to_module == "Core.Ledger.Report" and
                 &1.to_function == "sum" and &1.to_arity == 1)
           )
  end

  test "callbacks are symbols of their own kind", %{analysis: a} do
    callback = symbol(a, "Core.Ledger", "post", 1)

    assert callback.kind == "callback"
    assert callback.spec =~ "@callback post(term()) :: :ok"
  end

  test "module facts: doc, behaviours, uses, struct, types, completeness", %{analysis: a} do
    [ledger, entry] = a.modules

    assert ledger.name == "Core.Ledger"
    assert ledger.moduledoc =~ "Credits and debits."
    assert ledger.behaviours == ["Core.Store"]
    assert ledger.uses == ["GenServer"]
    assert ledger.struct_fields == ["id", "balance"]

    assert ledger.types == [
             %{name: "amount", arity: 0, visibility: "type"},
             %{name: "row", arity: 1, visibility: "typep"}
           ]

    # `use GenServer` may inject functions the source does not show.
    assert ledger.completeness == "use_injected"

    assert entry.name == "Core.Ledger.Entry"
    assert entry.parent == "Core.Ledger"
    assert entry.completeness == "complete"
    assert ledger.line == 1 and entry.line < entry.end_line and entry.end_line < ledger.end_line
  end

  test "nested module functions are found at any indentation", %{analysis: a} do
    assert symbol(a, "Core.Ledger.Entry", "build", 2)

    assert symbol(a, "Core.Ledger.Entry", "store", 1).end_line >
             symbol(a, "Core.Ledger.Entry", "store", 1).def_line
  end

  test "pipes and captures count the right arity", %{analysis: a} do
    calls =
      for r <- a.references,
          r.kind in ["call", "capture", "local_call"],
          do: {r.kind, r.to_module, r.to_function, r.to_arity}

    # `ledger |> Entry.build(amount)` calls build/2, then `|> persist(opts)` persist/2.
    assert {"call", "Core.Ledger.Entry", "build", 2} in calls
    assert {"local_call", "Core.Ledger", "persist", 2} in calls
    assert {"capture", "Core.Ledger.Entry", "store", 1} in calls
    # `&persist/2` is a local capture of a defined function.
    assert Enum.count(calls, &(&1 == {"local_call", "Core.Ledger", "persist", 2})) == 2
    # Kernel and imported calls are not recorded as local calls.
    refute Enum.any?(calls, &match?({"local_call", _, "is_integer", _}, &1))
  end

  test "references know where they come from", %{analysis: a} do
    build =
      Enum.find(a.references, &(&1.kind == "call" and &1.to_function == "build"))

    assert build.from_module == "Core.Ledger"
    assert build.from_function == "post/3"
    assert is_integer(build.line)
  end

  test "names computed at compile time are reported, not invented" do
    analysis =
      SourceAnalysis.analyze("""
      defmodule Gen do
        for name <- [:a, :b] do
          def unquote(name)(), do: unquote(name)
        end

        defmacro __using__(_) do
          quote do
            def injected, do: :ok
          end
        end
      end
      """)

    assert [%{kind: :dynamic_definition}] = analysis.diagnostics
    [gen] = analysis.modules
    assert gen.completeness == "dynamic"
    # The def inside quote belongs to whoever uses Gen, not to Gen.
    refute Enum.any?(analysis.symbols, &(&1.name == "injected"))
    assert [%{name: "__using__", kind: "defmacro"}] = analysis.symbols
  end

  test "protocols and implementations" do
    analysis =
      SourceAnalysis.analyze("""
      defprotocol Shape do
        def area(shape)
      end

      defimpl Shape, for: Square do
        def area(%{side: s}), do: s * s
      end
      """)

    assert [%{name: "Shape", kind: "protocol"}, %{name: "Shape.Square", kind: "impl"}] =
             analysis.modules

    assert Enum.any?(analysis.symbols, &(&1.module == "Shape" and &1.name == "area"))
    assert Enum.any?(analysis.symbols, &(&1.module == "Shape.Square" and &1.name == "area"))
  end

  test "parsing new identifiers creates no atoms" do
    unique = System.unique_integer([:positive])

    source = """
    defmodule Atomless#{unique}.Mod#{unique} do
      def fresh_fun_#{unique}(fresh_arg_#{unique}), do: :fresh_atom_#{unique}
    end
    """

    # Load parser dependencies before measuring the VM-wide counter.
    SourceAnalysis.analyze(String.replace(source, Integer.to_string(unique), "warmup"))
    before = :erlang.system_info(:atom_count)
    analysis = SourceAnalysis.analyze(source)
    after_count = :erlang.system_info(:atom_count)

    assert analysis.defined_modules == ["Atomless#{unique}.Mod#{unique}"]
    assert [%{name: "fresh_fun_" <> _}] = analysis.symbols
    assert after_count == before

    for name <- [
          "Elixir.Atomless#{unique}.Mod#{unique}",
          "Atomless#{unique}",
          "Mod#{unique}",
          "fresh_fun_#{unique}",
          "fresh_arg_#{unique}",
          "fresh_atom_#{unique}"
        ] do
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end
end
