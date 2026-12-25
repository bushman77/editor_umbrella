defmodule Llm.SpecsTest do
  use ExUnit.Case, async: true

  doctest Llm.Specs

  alias Llm.Specs

  # Anchored to the repo root: umbrella test recursion runs each app's tests
  # from that app's own directory, where a relative "apps/*/lib/**/*.ex"
  # matches nothing. Computed at runtime — module attributes cannot call
  # functions defined in the same module.
  defp find_repo_root(dir) do
    if File.regular?(Path.join(dir, "mix.exs")) and File.dir?(Path.join(dir, "apps")) do
      dir
    else
      find_repo_root(Path.dirname(dir))
    end
  end

  defp repo_root, do: find_repo_root(__DIR__)

  defp parse!(text) do
    {:ok, spec} = Specs.parse(text)
    spec
  end

  describe "parse/1" do
    test "splits a spec into name, arity, arguments and return type" do
      spec = parse!("@spec fetch(String.t(), keyword()) :: {:ok, map()} | {:error, term()}")

      assert spec.name == "fetch"
      assert spec.arity == 2
      assert spec.args == ["String.t()", "keyword()"]
      assert spec.return == "{:ok, map()} | {:error, term()}"
    end

    test "accepts the text with or without the @spec prefix" do
      assert parse!("@spec a(t()) :: :ok") == parse!("a(t()) :: :ok")
    end

    test "zero arity, with or without parentheses" do
      assert parse!("@spec version() :: String.t()").arity == 0
      assert parse!("@spec version :: String.t()").arity == 0
      assert parse!("@spec version :: String.t()").args == []
    end

    test "names ending in ? and ! are kept whole" do
      assert parse!("@spec valid?(t()) :: boolean()").name == "valid?"
      assert parse!("@spec fetch!(t()) :: map()").name == "fetch!"
    end

    test "a when guard is dropped from the return type" do
      spec = parse!("@spec map(Enumerable.t(), (el -> res)) :: [res] when el: var, res: var")

      assert spec.arity == 2
      assert spec.return == "[res]"
    end

    test "a multi-line spec collapses to one line" do
      spec =
        parse!("""
        @spec build(String.t(), keyword()) ::
                {:ok, map()}
                | {:error, term()}
        """)

      assert spec.args == ["String.t()", "keyword()"]
      assert spec.return == "{:ok, map()} | {:error, term()}"
    end

    test "commas inside an argument's own brackets do not split it" do
      spec = parse!("@spec run(%{a: integer(), b: atom()}, [{:ok, term()}]) :: :ok")

      assert spec.arity == 2
      assert spec.args == ["%{a: integer(), b: atom()}", "[{:ok, term()}]"]
    end

    test "an anonymous function argument is one argument" do
      spec = parse!("@spec each(t(), (term(), term() -> :ok)) :: :ok")

      assert spec.arity == 2
      assert spec.args == ["t()", "(term(), term() -> :ok)"]
    end

    test "the :: inside a bitstring type does not split the spec" do
      spec = parse!("@spec decode(<<_::8, _::_*16>>) :: {:ok, binary()}")

      assert spec.arity == 1
      assert spec.args == ["<<_::8, _::_*16>>"]
      assert spec.return == "{:ok, binary()}"
    end

    test "a :: inside a quoted string does not split the spec" do
      spec = parse!(~S|@spec tag(String.t()) :: {:tagged, "a :: b"}|)

      assert spec.return == ~S|{:tagged, "a :: b"}|
    end

    test "keyword and map return types survive intact" do
      assert parse!("@spec opts() :: [timeout: timeout(), name: atom()]").return ==
               "[timeout: timeout(), name: atom()]"

      assert parse!("@spec shape() :: %{required(:a) => integer()}").return ==
               "%{required(:a) => integer()}"
    end

    test "callbacks are read too, and say so" do
      spec = parse!("@callback handle(messages :: [map()], opts :: keyword()) :: {:ok, map()}")

      assert spec.kind == :callback
      assert spec.name == "handle"
      assert spec.arity == 2
      assert spec.args == ["[map()]", "keyword()"], "named arguments keep the type, not the name"
    end

    test "macrocallbacks too" do
      assert parse!("@macrocallback expand(t()) :: Macro.t()").kind == :macrocallback
    end

    test "a plain spec is kind :spec, with or without the prefix" do
      assert parse!("@spec a() :: :ok").kind == :spec
      assert parse!("a() :: :ok").kind == :spec
    end

    test "a named argument that is a bitstring keeps its own ::" do
      spec = parse!("@callback decode(data :: <<_::8>>) :: :ok")

      assert spec.args == ["<<_::8>>"]
    end

    test "text that is not a spec is an error rather than a crash" do
      assert Specs.parse("@spec") == :error
      assert Specs.parse("") == :error
      assert Specs.parse("just some prose") == :error
      assert Specs.parse("@spec :: :ok") == :error
      assert Specs.parse("@spec thing() ::") == :error
      assert Specs.parse(nil) == :error
    end
  end

  describe "parse_all/1" do
    test "reads the newline-joined clauses SourceAnalysis puts on symbol.spec" do
      text = "@spec parse(binary()) :: {:ok, term()}\n@spec parse(nil) :: :error"

      assert [first, second] = Specs.parse_all(text)
      assert first.args == ["binary()"]
      assert second.return == ":error"
    end

    test "keeps multi-line clauses together" do
      text = """
      @spec a(integer()) ::
              :ok
      @spec b(atom()) :: :error
      """

      assert [a, b] = Specs.parse_all(text)
      assert {a.name, a.return} == {"a", ":ok"}
      assert {b.name, b.return} == {"b", ":error"}
    end

    test "a block mixing specs and callbacks keeps both" do
      text = "@spec a() :: :ok\n@callback b(t()) :: :ok"

      assert [a, b] = Specs.parse_all(text)
      assert {a.kind, a.name} == {:spec, "a"}
      assert {b.kind, b.name} == {:callback, "b"}
    end

    test "drops clauses that do not parse instead of failing the batch" do
      text = "@spec good() :: :ok\n@spec !!!\n@spec also_good(t()) :: :ok"

      assert Specs.parse_all(text) |> Enum.map(& &1.name) == ["good", "also_good"]
    end

    test "nil and empty text yield nothing" do
      assert Specs.parse_all(nil) == []
      assert Specs.parse_all("") == []
    end
  end

  describe "against every spec in this repo" do
    test "parses the specs SourceAnalysis extracts, with matching arity" do
      symbols =
        repo_root()
        |> Path.join("apps/*/lib/**/*.ex")
        |> Path.wildcard()
        |> Enum.flat_map(fn path ->
          path
          |> File.read!()
          |> Llm.SourceAnalysis.analyze()
          |> Map.get(:symbols)
        end)
        |> Enum.filter(&is_binary(&1.spec))

      assert length(symbols) > 100, "expected the repo to be spec-heavy"

      failures =
        Enum.flat_map(symbols, fn symbol ->
          case Specs.parse_all(symbol.spec) do
            [] -> [{symbol.module, symbol.name, :unparsed}]
            specs -> arity_mismatches(symbol, specs)
          end
        end)

      assert failures == []
    end

    defp arity_mismatches(symbol, specs) do
      if Enum.any?(specs, &(&1.arity in symbol.arities and &1.name == symbol.name)) do
        []
      else
        [{symbol.module, symbol.name, symbol.arities, Enum.map(specs, & &1.arity)}]
      end
    end
  end
end
