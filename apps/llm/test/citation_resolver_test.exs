defmodule Llm.CitationResolverTest do
  use ExUnit.Case, async: true
  alias Llm.CitationResolver
  alias Llm.Evaluation.Groundside

  test "replay multiline and tagged-call cases with explicitly observed fixture rows" do
    {files, cases} = Groundside.load!()

    for {id, group, from, to, observed} <- [
          {"groundside_010", 0, 117, 118, 117..118},
          {"groundside_015", 1, 52, 51, 51..52},
          {"groundside_018", 0, 236, 109, [108, 109, 111, 112, 236]}
        ] do
      q = Enum.find(cases, &(&1["id"] == id))
      [path, _, _] = Enum.at(q["refs"], group)
      lines = String.split(files[path], "\n")
      rows = Map.new(observed, &{{path, &1}, Enum.fetch!(lines, &1 - 1)})
      ref = "#{path}:#{from}"
      expected = "#{path}:#{to}"
      resolve = fn data -> CitationResolver.resolve(q["prompt"], q["answer"], [ref], data) end
      assert {[^expected], [%{from: ^ref, to: ^expected}]} = resolve.(rows)
      assert {[^ref], []} = resolve.(Map.delete(rows, {path, to}))
    end
  end

  test "ambiguous tagged calls stay unchanged" do
    rows = %{
      {"demo.ex", 1} => "defp route(a, b) do",
      {"demo.ex", 3} => "match?({:sample, _}, e) ->",
      {"demo.ex", 4} => "route(a, e)",
      {"demo.ex", 6} => "match?({:sample, _}, f) ->",
      {"demo.ex", 7} => "route(a, f)"
    }

    assert {["demo.ex:1"], []} =
             CitationResolver.resolve(
               "Which function receives tagged sample events?",
               "route/2",
               ["demo.ex:1"],
               rows
             )
  end
end
