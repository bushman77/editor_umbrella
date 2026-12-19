defmodule Llm.CppClientTest do
  @moduledoc """
  The in-process backend's translation layer.

  Every mismatch between this project's OpenAI-shaped options and LlamaCppEx's
  own names fails silently -- the library falls back to its default rather than
  raising -- so each mapping is pinned here. These tests are pure and run with
  or without the NIF library installed.
  """

  use ExUnit.Case, async: true

  alias Llm.Client
  alias Llm.CppClient

  @ctx 32_768

  describe "translate_opts/2" do
    test "renames every sampling option LlamaCppEx spells differently" do
      {opts, _warnings} =
        CppClient.translate_opts(
          [
            temperature: 0.2,
            top_p: 0.8,
            top_k: 20,
            min_p: 0.05,
            presence_penalty: 1.0,
            frequency_penalty: 0.5,
            repeat_penalty: 1.1,
            seed: 7
          ],
          @ctx
        )

      assert opts[:temp] == 0.2
      assert opts[:penalty_present] == 1.0
      assert opts[:penalty_freq] == 0.5
      assert opts[:penalty_repeat] == 1.1
      # Names that happen to match must still come through.
      assert opts[:top_p] == 0.8
      assert opts[:top_k] == 20
      assert opts[:min_p] == 0.05
      assert opts[:seed] == 7

      # The library would ignore these and quietly sample at its own defaults.
      refute Keyword.has_key?(opts, :temperature)
      refute Keyword.has_key?(opts, :presence_penalty)
      refute Keyword.has_key?(opts, :frequency_penalty)
      refute Keyword.has_key?(opts, :repeat_penalty)
    end

    test "always sets n_ctx, because the library default of 2048 would truncate" do
      {opts, _warnings} = CppClient.translate_opts([], @ctx)

      assert opts[:n_ctx] == @ctx
    end

    test "max_tokens falls back to the client default rather than the library's 256" do
      {opts, _warnings} = CppClient.translate_opts([], @ctx)
      assert opts[:max_tokens] == Client.default_max_tokens()

      {opts, _warnings} = CppClient.translate_opts([max_tokens: 512], @ctx)
      assert opts[:max_tokens] == 512
    end

    test "tool_choice becomes an atom, which is what the library expects" do
      for {given, expected} <- [{"auto", :auto}, {"none", :none}, {"required", :required}] do
        {opts, _warnings} =
          CppClient.translate_opts([tools: [%{type: "function"}], tool_choice: given], @ctx)

        assert opts[:tool_choice] == expected
      end

      {opts, _warnings} = CppClient.translate_opts([tools: [%{type: "function"}]], @ctx)
      assert opts[:tool_choice] == :auto
      assert opts[:parallel_tool_calls] == false
    end

    test "no tools means no tool keys at all" do
      {opts, _warnings} = CppClient.translate_opts([], @ctx)

      refute Keyword.has_key?(opts, :tools)
      refute Keyword.has_key?(opts, :tool_choice)
    end

    test "a json schema is passed through when nothing conflicts" do
      schema = %{"type" => "object", "properties" => %{"ok" => %{"type" => "boolean"}}}

      {opts, warnings} =
        CppClient.translate_opts(
          [
            response_format: %{
              "type" => "json_schema",
              "json_schema" => %{"schema" => schema}
            }
          ],
          @ctx
        )

      assert opts[:json_schema] == schema
      assert warnings == []
    end

    test "a schema alongside tools is dropped with a warning instead of raising" do
      # LlamaCppEx raises ArgumentError for this combination unless
      # tool_choice is :none. A dropped constraint is recoverable mid-round;
      # a raise is not.
      {opts, warnings} =
        CppClient.translate_opts(
          [
            tools: [%{type: "function"}],
            response_format: %{"type" => "json_schema", "json_schema" => %{"schema" => %{}}}
          ],
          @ctx
        )

      refute Keyword.has_key?(opts, :json_schema)
      assert Enum.any?(warnings, &(&1 =~ "response_format dropped"))
    end

    test "stop sequences are reported as unsupported rather than dropped silently" do
      {opts, warnings} =
        CppClient.translate_opts([stop: Llm.ModelOutput.loop_stop_sequences()], @ctx)

      refute Keyword.has_key?(opts, :stop)
      assert Enum.any?(warnings, &(&1 =~ "stop sequences"))
    end
  end

  describe "to_response_body/2 feeds the shared parser" do
    test "a text answer parses into the loop's completion contract" do
      completion = %{
        choices: [%{finish_reason: "stop", message: %{role: "assistant", content: "hi there"}}],
        usage: %{prompt_tokens: 11, completion_tokens: 2, total_tokens: 13}
      }

      assert {:ok, parsed} =
               completion
               |> CppClient.to_response_body([])
               |> Client.parse_completion_body()

      assert parsed.content == "hi there"
      assert parsed.finish_reason == "stop"
      assert parsed.tool_calls == []
      # ToolLoop.log_usage/2 reads this exact path.
      assert parsed.raw["usage"]["prompt_tokens"] == 11
    end

    test "tool calls arrive normalized, with arguments decoded" do
      completion = %{
        choices: [
          %{
            finish_reason: "tool_calls",
            message: %{
              role: "assistant",
              content: nil,
              tool_calls: [
                %{
                  id: "call_1",
                  type: "function",
                  function: %{name: "editor_read_file", arguments: ~s({"path":"a.ex"})}
                }
              ]
            }
          }
        ],
        usage: %{prompt_tokens: 9}
      }

      assert {:ok, parsed} =
               completion
               |> CppClient.to_response_body([])
               |> Client.parse_completion_body()

      assert [call] = parsed.tool_calls
      assert call.name == "editor_read_file"
      assert call.arguments == %{"path" => "a.ex"}
      assert call.id == "call_1"
      # The assistant turn has to be replayable alongside the tool result.
      assert parsed.message["tool_calls"] |> hd() |> get_in(["function", "name"]) ==
               "editor_read_file"
    end

    test "leaked reasoning is stripped by the shared parser, as on the HTTP path" do
      completion = %{
        choices: [
          %{
            finish_reason: "stop",
            message: %{role: "assistant", content: "<think>hmm</think>the answer"}
          }
        ],
        usage: %{}
      }

      assert {:ok, parsed} =
               completion
               |> CppClient.to_response_body([])
               |> Client.parse_completion_body()

      assert parsed.content == "the answer"
    end
  end

  describe "when the backend is not running" do
    # The default backend is :http, so Llm.Application does not start
    # Llm.CppModel. This holds whether or not the NIF library is installed.
    test "the model holder reports why there is no handle instead of crashing" do
      assert {:error, :not_started} = Llm.CppModel.handle()
    end

    test "chat_completion surfaces that error rather than raising" do
      assert {:error, :not_started} = CppClient.chat_completion([%{role: "user", content: "hi"}])
    end
  end
end
