defmodule LlmServer.ToolCallsTest do
  use ExUnit.Case, async: true

  doctest LlmServer.ToolCalls

  alias LlmServer.ToolCalls

  defp names(calls), do: Enum.map(calls, & &1["function"]["name"])
  defp arguments(call), do: Jason.decode!(call["function"]["arguments"])

  describe "extract/1 with well-formed blocks" do
    test "pulls one tool call out and leaves the prose behind" do
      text = """
      I'll read the file first.
      <tool_call>
      {"name": "editor_read_file", "arguments": {"root": "/w", "path": "mix.exs"}}
      </tool_call>
      """

      {content, [call]} = ToolCalls.extract(text)

      assert content == "I'll read the file first."
      assert call["type"] == "function"
      assert call["function"]["name"] == "editor_read_file"
      assert arguments(call) == %{"root" => "/w", "path" => "mix.exs"}
    end

    test "a block with no prose around it empties the content" do
      text = ~s(<tool_call>{"name": "ping", "arguments": {}}</tool_call>)

      assert {"", [call]} = ToolCalls.extract(text)
      assert arguments(call) == %{}
    end

    test "multiple calls keep their order and get distinct ids" do
      text = """
      <tool_call>
      {"name": "editor_read_file", "arguments": {"path": "a.ex"}}
      </tool_call>
      <tool_call>
      {"name": "editor_read_file", "arguments": {"path": "b.ex"}}
      </tool_call>
      """

      {content, calls} = ToolCalls.extract(text)

      assert content == ""
      assert names(calls) == ["editor_read_file", "editor_read_file"]
      assert Enum.map(calls, &arguments/1) == [%{"path" => "a.ex"}, %{"path" => "b.ex"}]
      assert calls |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == 2
    end

    test "prose between two calls is kept" do
      text =
        ~s(first\n<tool_call>{"name": "a", "arguments": {}}</tool_call>\nthen\n) <>
          ~s(<tool_call>{"name": "b", "arguments": {}}</tool_call>\ndone)

      {content, calls} = ToolCalls.extract(text)

      assert content == "first\n\nthen\n\ndone"
      assert names(calls) == ["a", "b"]
    end
  end

  describe "extract/1 argument edge cases" do
    test "double-encoded arguments are decoded" do
      text = ~s(<tool_call>{"name": "ping", "arguments": "{\\"n\\": 1}"}</tool_call>)

      assert {"", [call]} = ToolCalls.extract(text)
      assert arguments(call) == %{"n" => 1}
    end

    test "missing arguments become an empty object" do
      text = ~s(<tool_call>{"name": "ping"}</tool_call>)

      assert {"", [call]} = ToolCalls.extract(text)
      assert call["function"]["arguments"] == "{}"
    end

    test "nested objects, lists, numbers and booleans survive the round trip" do
      nested = %{
        "path" => "lib/a.ex",
        "lines" => [1, 2, 3],
        "max_bytes" => 4000,
        "all" => true,
        "opts" => %{"deep" => %{"deeper" => nil}}
      }

      text = ~s(<tool_call>{"name": "ping", "arguments": #{Jason.encode!(nested)}}</tool_call>)

      assert {"", [call]} = ToolCalls.extract(text)
      assert arguments(call) == nested
    end

    test "newlines inside a string argument are preserved" do
      code = "defmodule A do\n  def b, do: :c\nend\n"

      text =
        ~s(<tool_call>{"name": "write", "arguments": {"content": #{Jason.encode!(code)}}}</tool_call>)

      assert {"", [call]} = ToolCalls.extract(text)
      assert arguments(call) == %{"content" => code}
    end

    test "arguments that are a string but not JSON make the block malformed" do
      text = ~s(<tool_call>{"name": "ping", "arguments": "not json"}</tool_call>)

      assert {content, []} = ToolCalls.extract(text)
      assert content == text
    end
  end

  describe "extract/1 with malformed blocks" do
    test "unparseable JSON stays in the content" do
      text = ~s(<tool_call>\n{"name": "ping", "arguments": {oops}}\n</tool_call>)

      assert ToolCalls.extract(text) == {text, []}
    end

    test "an unclosed block stays in the content" do
      text = ~s(<tool_call>\n{"name": "ping", "arguments": {}}\n)

      assert ToolCalls.extract(text) == {String.trim(text), []}
    end

    test "a missing name makes the block malformed" do
      text = ~s(<tool_call>{"arguments": {"n": 1}}</tool_call>)

      assert ToolCalls.extract(text) == {text, []}
    end

    test "a well-formed block next to a malformed one is still extracted" do
      good = ~s(<tool_call>{"name": "ok", "arguments": {}}</tool_call>)
      bad = ~s(<tool_call>{"name": oops}</tool_call>)

      {content, calls} = ToolCalls.extract(good <> "\n" <> bad)

      assert names(calls) == ["ok"]
      assert content == bad
    end

    test "a bare JSON object is left alone for Llm.ModelOutput" do
      text = ~s({"name": "ping", "arguments": {"n": 1}})

      assert ToolCalls.extract(text) == {text, []}
    end

    test "plain prose comes back trimmed with no calls" do
      assert ToolCalls.extract("  Just an answer.\n") == {"Just an answer.", []}
    end
  end

  describe "extract/1 with the Qwen3-Coder XML shape" do
    test "parameters become arguments" do
      text = """
      <function=editor_read_file>
      <parameter=path>
      mix.exs
      </parameter>
      <parameter=max_bytes>
      4000
      </parameter>
      </function>
      """

      {content, [call]} = ToolCalls.extract(text)

      assert content == ""
      assert call["function"]["name"] == "editor_read_file"
      assert arguments(call) == %{"path" => "mix.exs", "max_bytes" => 4000}
    end

    test "the tagged shape wins when both appear" do
      text =
        ~s(<tool_call>{"name": "tagged", "arguments": {}}</tool_call>) <>
          "<function=xml><parameter=a>1</parameter></function>"

      {_content, calls} = ToolCalls.extract(text)

      assert names(calls) == ["tagged"]
    end
  end

  describe "encode_tool/1" do
    test "wraps a bare function body and puts type first" do
      assert ToolCalls.encode_tool(%{"name" => "ping"}) ==
               ~s({"type":"function","function":{"name":"ping"}})
    end

    test "atom-keyed schemas render the same as string-keyed ones" do
      atoms = %{type: "function", function: %{name: "ping", parameters: %{type: :object}}}

      strings = %{
        "type" => "function",
        "function" => %{"name" => "ping", "parameters" => %{"type" => "object"}}
      }

      assert ToolCalls.encode_tool(atoms) == ToolCalls.encode_tool(strings)
    end

    test "the whole schema is preserved" do
      tool = %{
        "type" => "function",
        "function" => %{
          "name" => "editor_patch_file",
          "description" => "Applies a patch.",
          "parameters" => %{
            "type" => "object",
            "properties" => %{"path" => %{"type" => "string"}},
            "required" => ["path"]
          }
        }
      }

      assert tool |> ToolCalls.encode_tool() |> Jason.decode!() == tool
    end
  end
end
