defmodule Llm.SpecsTest do
  use ExUnit.Case, async: true

  doctest Llm.Specs

  alias Llm.Specs

  defp names(specs), do: Enum.map(specs, &{&1.name, &1.arity})

  describe "extract/1" do
    test "reads the module, name, arity, arguments and return type" do
      source = """
      defmodule Repo do
        @spec fetch(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
        def fetch(id, opts), do: {id, opts}
      end
      """

      assert [spec] = Specs.extract(source)
      assert spec.module == Repo
      assert spec.name == :fetch
      assert spec.arity == 2
      assert spec.args == ["String.t()", "keyword()"]
      assert spec.return == "{:ok, map()} | {:error, term()}"
    end

    test "records the line the spec is on" do
      source = """
      defmodule A do
        def untyped, do: :ok

        @spec typed() :: :ok
        def typed, do: :ok
      end
      """

      assert [spec] = Specs.extract(source)
      assert spec.line == 4
    end

    test "zero arity is zero arguments, with or without parentheses" do
      source = """
      defmodule A do
        @spec with_parens() :: :ok
        @spec without_parens :: :ok
      end
      """

      assert specs = Specs.extract(source)
      assert names(specs) == [{:with_parens, 0}, {:without_parens, 0}]
      assert Enum.all?(specs, &(&1.args == []))
    end

    test "a when guard is unwrapped rather than skipped" do
      source = """
      defmodule A do
        @spec map(Enumerable.t(), (element -> result)) :: [result] when element: var, result: var
        def map(enum, fun), do: Enum.map(enum, fun)
      end
      """

      assert [spec] = Specs.extract(source)
      assert spec.name == :map
      assert spec.arity == 2
      assert spec.return == "[result]"
    end

    test "every clause of a multi-clause spec is kept" do
      source = """
      defmodule A do
        @spec parse(binary()) :: {:ok, term()}
        @spec parse(nil) :: :error
        def parse(nil), do: :error
        def parse(bin), do: {:ok, bin}
      end
      """

      specs = Specs.extract(source)

      assert names(specs) == [{:parse, 1}, {:parse, 1}]
      assert Enum.map(specs, & &1.return) == ["{:ok, term()}", ":error"]
    end

    test "nested modules concatenate the way Elixir does" do
      source = """
      defmodule Outer do
        @spec outer() :: :ok
        def outer, do: :ok

        defmodule Inner do
          @spec inner() :: :ok
          def inner, do: :ok
        end

        @spec after_inner() :: :ok
        def after_inner, do: :ok
      end
      """

      assert [outer, inner, after_inner] = Specs.extract(source)
      assert outer.module == Outer
      assert inner.module == Outer.Inner
      # The stack has to pop, or this one inherits Outer.Inner.
      assert after_inner.module == Outer
    end

    test "sibling modules in one file are kept apart" do
      source = """
      defmodule A do
        @spec a() :: :ok
      end

      defmodule B do
        @spec b() :: :ok
      end
      """

      assert [a, b] = Specs.extract(source)
      assert a.module == A
      assert b.module == B
    end

    test "a spec outside any module has no module" do
      assert [spec] = Specs.extract("@spec loose() :: :ok")
      assert spec.module == nil
    end

    test "source with no specs yields nothing" do
      assert Specs.extract("defmodule A do\n  def a, do: :ok\nend") == []
    end

    test "source that does not parse yields nothing rather than raising" do
      assert Specs.extract("defmodule A do") == []
      assert Specs.extract("@spec (((") == []
    end

    test "non-binary input yields nothing" do
      assert Specs.extract(nil) == []
    end

    test "other module attributes are ignored" do
      source = """
      defmodule A do
        @type t :: map()
        @callback handle(t()) :: :ok
        @moduledoc "not a spec"
        @spec real(t()) :: :ok
      end
      """

      assert names(Specs.extract(source)) == [{:real, 1}]
    end
  end

  describe "for_name/2" do
    test "filters to one function across its clauses" do
      source = """
      defmodule A do
        @spec wanted(integer()) :: integer()
        @spec wanted(nil) :: nil
        @spec other(atom()) :: atom()
      end
      """

      assert names(Specs.for_name(source, :wanted)) == [{:wanted, 1}, {:wanted, 1}]
      assert Specs.for_name(source, :missing) == []
    end
  end

  describe "against this repo's own source" do
    test "reads every spec in a real module" do
      specs =
        "lib/llm/specs.ex"
        |> Path.expand(__DIR__ |> Path.join("../.."))
        |> File.read!()
        |> Specs.extract()

      assert {:extract, 1} in names(specs)
      assert {:for_name, 2} in names(specs)
      assert Enum.all?(specs, &(&1.module == Llm.Specs))
      assert Enum.all?(specs, &is_integer(&1.line))
    end

    test "a module whose specs carry defaults and multiple arities" do
      specs =
        "lib/llm/source_types.ex"
        |> Path.expand(__DIR__ |> Path.join("../.."))
        |> File.read!()
        |> Specs.extract()

      assert {:code?, 1} in names(specs)
      assert {:language, 2} in names(specs)
      assert Enum.find(specs, &(&1.name == :code?)).return == "boolean()"
    end
  end
end
