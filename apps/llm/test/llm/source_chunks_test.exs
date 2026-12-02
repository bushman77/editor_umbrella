defmodule Llm.SourceChunksTest do
  use ExUnit.Case, async: true

  alias Llm.SourceChunks

  @source """
  defmodule Outer do
    @moduledoc "Outer."
    alias Outer.Inner

    @limit 3

    @doc "One."
    def one, do: Inner.two()

    defmodule Inner do
      def two do
        :two
      end
    end

    @spec three(integer()) :: integer()
    defp three(x), do: x + @limit
  end
  """

  defp chunks(source, opts \\ []),
    do: SourceChunks.chunks(source, Llm.SourceAnalysis.analyze(source), opts)

  test "one chunk per function, with its docs and spec, at any nesting" do
    by_symbol = for c <- chunks(@source), c.symbol, into: %{}, do: {c.symbol, c}

    assert by_symbol["one/0"].content =~ ~s(@doc "One.")
    assert by_symbol["one/0"].module == "Outer"
    assert by_symbol["two/0"].module == "Outer.Inner"
    assert by_symbol["two/0"].content =~ "def two do"
    assert by_symbol["three/1"].content =~ "@spec three(integer()) :: integer()"
    assert Enum.all?(Map.values(by_symbol), &(&1.strategy == "symbol"))
  end

  test "module headers carry the moduledoc and aliases; nothing meaningful is left out" do
    all = chunks(@source)
    header = Enum.find(all, &(&1.strategy == "module_header" and &1.module == "Outer"))

    assert header.content =~ ~s(@moduledoc "Outer.")
    assert header.content =~ "alias Outer.Inner"
    assert header.content =~ "@limit 3"

    covered = all |> Enum.flat_map(&Enum.to_list(&1.start_line..&1.end_line)) |> MapSet.new()

    uncovered =
      @source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {text, n} -> String.trim(text) in ["", "end"] or n in covered end)

    assert uncovered == []
  end

  test "long functions are split into overlapping parts that keep their symbol" do
    body = Enum.map_join(1..300, "\n", &"    x#{&1} = #{&1}")
    source = "defmodule Big do\n  def big do\n#{body}\n  end\nend\n"
    parts = source |> chunks(max_symbol_lines: 160) |> Enum.filter(&(&1.symbol == "big/0"))

    assert length(parts) >= 3
    assert Enum.all?(parts, &(&1.strategy == "symbol_part"))
    assert Enum.all?(Enum.zip(parts, tl(parts)), fn {a, b} -> b.start_line <= a.end_line end)
  end

  test "unparseable source and other languages fall back to line windows" do
    broken = "defmodule Half do\n  def run(\n" <> String.duplicate("line\n", 200)

    assert [%{strategy: "line_window", start_line: 1} | _] = windows = chunks(broken)
    assert length(windows) == 2

    js = SourceChunks.chunks(String.duplicate("let a = 1;\n", 50))
    assert [%{strategy: "line_window", start_line: 1, end_line: 50}] = js
  end

  test "chunks carry a content hash" do
    [chunk | _] = chunks(@source)

    assert chunk.content_sha256 ==
             :crypto.hash(:sha256, chunk.content) |> Base.encode16(case: :lower)
  end
end
