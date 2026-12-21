defmodule LlmServer.ChatTemplateTest do
  use ExUnit.Case, async: true

  doctest LlmServer.ChatTemplate

  alias LlmServer.ChatTemplate

  @ping_tool %{
    "type" => "function",
    "function" => %{
      "name" => "editor_read_file",
      "description" => "Reads a file.",
      "parameters" => %{"type" => "object", "properties" => %{}}
    }
  }

  describe "plain turns" do
    test "renders system, user and assistant turns with Qwen's markers" do
      prompt =
        ChatTemplate.render(
          [
            %{"role" => "system", "content" => "You are a coding assistant."},
            %{"role" => "user", "content" => "Explain this module."},
            %{"role" => "assistant", "content" => "It parses tokens."},
            %{"role" => "user", "content" => "And the next one?"}
          ],
          thinking: false
        )

      assert prompt ==
               "<|im_start|>system\nYou are a coding assistant.<|im_end|>\n" <>
                 "<|im_start|>user\nExplain this module.<|im_end|>\n" <>
                 "<|im_start|>assistant\nIt parses tokens.<|im_end|>\n" <>
                 "<|im_start|>user\nAnd the next one?<|im_end|>\n" <>
                 "<|im_start|>assistant\n<think>\n\n</think>\n\n"
    end

    test "omits the system turn when there is no system message and no tools" do
      prompt = ChatTemplate.render([%{"role" => "user", "content" => "hi"}])

      refute String.contains?(prompt, "<|im_start|>system")
      assert prompt == "<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n"
    end

    test "accepts atom keys and a message list that ends mid-conversation" do
      prompt = ChatTemplate.render([%{role: :user, content: "hi"}], add_generation_prompt: false)

      assert prompt == "<|im_start|>user\nhi<|im_end|>\n"
    end

    test "keeps only the text parts of multimodal content" do
      content = [
        %{"type" => "text", "text" => "look at this"},
        %{"type" => "image_url", "image_url" => %{"url" => "data:image/png;base64,AAAA"}}
      ]

      prompt =
        ChatTemplate.render([%{"role" => "user", "content" => content}],
          add_generation_prompt: false
        )

      assert prompt == "<|im_start|>user\nlook at this<|im_end|>\n"
    end
  end

  describe "thinking soft switch" do
    test "thinking on leaves the assistant turn open for the model's own block" do
      prompt = ChatTemplate.render([%{"role" => "user", "content" => "hi"}], thinking: true)

      assert String.ends_with?(prompt, "<|im_start|>assistant\n")
      refute String.contains?(prompt, "<think>")
    end

    test "thinking off pre-closes an empty think block" do
      prompt = ChatTemplate.render([%{"role" => "user", "content" => "hi"}], thinking: false)

      assert String.ends_with?(prompt, "<|im_start|>assistant\n<think>\n\n</think>\n\n")
    end

    test "reasoning left in an earlier assistant turn is dropped" do
      prompt =
        ChatTemplate.render(
          [%{"role" => "assistant", "content" => "<think>\nhmm\n</think>\n\nThe answer."}],
          add_generation_prompt: false
        )

      assert prompt == "<|im_start|>assistant\nThe answer.<|im_end|>\n"
    end
  end

  describe "tool definitions" do
    test "tools go into the system turn after the system content" do
      prompt =
        ChatTemplate.render(
          [
            %{"role" => "system", "content" => "Rules."},
            %{"role" => "user", "content" => "hi"}
          ],
          tools: [@ping_tool],
          add_generation_prompt: false
        )

      assert prompt ==
               "<|im_start|>system\nRules.\n\n" <>
                 ChatTemplate.tools_header() <>
                 "\n" <>
                 LlmServer.ToolCalls.encode_tool(@ping_tool) <>
                 "\n" <>
                 ChatTemplate.tools_footer() <>
                 "<|im_end|>\n" <>
                 "<|im_start|>user\nhi<|im_end|>\n"
    end

    test "tools create a system turn of their own when there is no system message" do
      prompt =
        ChatTemplate.render([%{"role" => "user", "content" => "hi"}],
          tools: [@ping_tool],
          add_generation_prompt: false
        )

      assert String.starts_with?(prompt, "<|im_start|>system\n# Tools\n")
    end

    test "the tools block carries Qwen's literal instructions" do
      header = ChatTemplate.tools_header()
      footer = ChatTemplate.tools_footer()

      assert String.starts_with?(header, "# Tools\n")
      assert header =~ "You may call one or more functions to assist with the user query."

      assert header =~
               "You are provided with function signatures within <tools></tools> XML tags:"

      assert String.ends_with?(header, "<tools>")

      assert String.starts_with?(footer, "</tools>\n")

      assert footer =~
               "For each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:"

      assert footer =~ ~s({"name": <function-name>, "arguments": <args-json-object>})
      assert String.ends_with?(footer, "</tool_call>")
    end

    test "every tool is rendered on its own line" do
      second = put_in(@ping_tool, ["function", "name"], "editor_list_files")

      prompt =
        ChatTemplate.render([%{"role" => "user", "content" => "hi"}],
          tools: [@ping_tool, second],
          add_generation_prompt: false
        )

      assert prompt =~
               "<tools>\n" <>
                 LlmServer.ToolCalls.encode_tool(@ping_tool) <>
                 "\n" <> LlmServer.ToolCalls.encode_tool(second) <> "\n</tools>"
    end
  end

  describe "assistant tool calls and tool results" do
    test "an assistant tool call renders as a tool_call block" do
      messages = [
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{
              "id" => "call_0",
              "type" => "function",
              "function" => %{
                "name" => "editor_read_file",
                "arguments" => ~s({"path":"mix.exs"})
              }
            }
          ]
        }
      ]

      prompt = ChatTemplate.render(messages, add_generation_prompt: false)

      assert prompt ==
               "<|im_start|>assistant\n" <>
                 ~s(<tool_call>\n{"name": "editor_read_file", "arguments": {"path":"mix.exs"}}\n</tool_call>) <>
                 "<|im_end|>\n"
    end

    test "content before a tool call is separated by a newline" do
      messages = [
        %{
          "role" => "assistant",
          "content" => "Let me look.",
          "tool_calls" => [
            %{
              "function" => %{"name" => "editor_read_file", "arguments" => %{"path" => "mix.exs"}}
            }
          ]
        }
      ]

      prompt = ChatTemplate.render(messages, add_generation_prompt: false)

      assert prompt =~ "assistant\nLet me look.\n<tool_call>"
    end

    test "consecutive tool results share one user turn" do
      messages = [
        %{"role" => "tool", "tool_call_id" => "a", "content" => "first"},
        %{"role" => "tool", "tool_call_id" => "b", "content" => "second"},
        %{"role" => "user", "content" => "thanks"}
      ]

      prompt = ChatTemplate.render(messages, add_generation_prompt: false)

      assert prompt ==
               "<|im_start|>user\n<tool_response>\nfirst\n</tool_response>" <>
                 "\n<tool_response>\nsecond\n</tool_response><|im_end|>\n" <>
                 "<|im_start|>user\nthanks<|im_end|>\n"
    end

    test "a tool result after an assistant turn opens its own user turn" do
      messages = [
        %{"role" => "assistant", "content" => "looking"},
        %{"role" => "tool", "tool_call_id" => "a", "content" => "result"}
      ]

      prompt = ChatTemplate.render(messages, add_generation_prompt: false)

      assert prompt ==
               "<|im_start|>assistant\nlooking<|im_end|>\n" <>
                 "<|im_start|>user\n<tool_response>\nresult\n</tool_response><|im_end|>\n"
    end

    test "a tool result first in the list still opens a user turn" do
      prompt =
        ChatTemplate.render([%{"role" => "tool", "content" => "only"}],
          add_generation_prompt: false
        )

      assert prompt == "<|im_start|>user\n<tool_response>\nonly\n</tool_response><|im_end|>\n"
    end

    test "a full tool round trips through the template" do
      messages = [
        %{"role" => "system", "content" => "Rules."},
        %{"role" => "user", "content" => "Read mix.exs"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{
              "function" => %{"name" => "editor_read_file", "arguments" => ~s({"path":"mix.exs"})}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => "call_0", "content" => "defmodule ..."}
      ]

      prompt = ChatTemplate.render(messages, tools: [@ping_tool])

      assert String.ends_with?(
               prompt,
               "<|im_start|>user\n<tool_response>\ndefmodule ...\n</tool_response><|im_end|>\n" <>
                 "<|im_start|>assistant\n"
             )
    end
  end
end
