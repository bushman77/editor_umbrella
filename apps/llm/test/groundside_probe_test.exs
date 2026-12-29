defmodule Llm.GroundsideProbeTest do
  use ExUnit.Case, async: false
  alias Llm.Evaluation.{Groundside, Probe}

  setup do
    settings =
      for k <- [:backend, :enabled, :venice_model, :venice_post, :venice_limit_cents],
          do: {k, Application.fetch_env(:llm, k)}

    env =
      for k <- ~w(VENICE_API_KEY VENICE_SYMBRELLA VENICE_BONSAI_PORT LLM_TOOL_WORKSPACE_ROOT),
          do: {k, System.get_env(k)}

    on_exit(fn ->
      for {k, v} <- env do
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end

      for {k, v} <- settings do
        case v do
          {:ok, value} -> Application.put_env(:llm, k, value)
          :error -> Application.delete_env(:llm, k)
        end
      end
    end)

    for {k, _} <- env, do: System.delete_env(k)
    System.put_env("VENICE_API_KEY", "offline-test")
    Application.put_env(:llm, :backend, :venice)
    Application.put_env(:llm, :enabled, true)
    Application.put_env(:llm, :venice_limit_cents, 25)
    Application.put_env(:llm, :venice_model, "fake")
    Application.put_env(:llm, :venice_post, &reply/2)
    {files, [q | _]} = Groundside.load!()
    %{files: files, q: q}
  end

  defp reply(_, opts) do
    messages = opts[:json].messages
    [_, root] = Regex.run(~r/Review Elixir source in (.+?)\. Use this/, hd(messages).content)
    send(self(), {:request_root, root})
    send(self(), {:last_instruction, List.last(messages).content})
    path = "apps/spacenova/lib/spacenova/story/groundside.ex"

    message =
      if Enum.any?(messages, &(Map.get(&1, :role) == "tool")) do
        %{"role" => "assistant", "content" => "ANSWER sol.groundside\nCITE #{path}:12 #{path}:17"}
      else
        args = Jason.encode!(%{root: root, path: path, start_line: 10, end_line: 18})
        function = %{"name" => "editor_read_file", "arguments" => args}
        call = %{"id" => "read-1", "type" => "function", "function" => function}
        %{"role" => "assistant", "content" => nil, "tool_calls" => [call]}
      end

    {:ok,
     %{
       status: 200,
       body: %{
         "choices" => [%{"message" => message}],
         "cost" => %{"usd" => 0.001},
         "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 20}
       }
     }}
  end

  test "two mock requests read evidence, score the answer, meter cost and remove the copy", ctx do
    row = Probe.run(ctx.files, ctx.q, 0.25)
    assert row.passed
    assert row.requests == 2
    assert_received {:last_instruction, instruction}
    assert instruction =~ "Output exactly two plain lines"
    assert instruction =~ "Cite exactly 2 distinct locations in the same file"
    refute instruction =~ "sol.groundside"
    refute instruction =~ "Report unresolved items explicitly"
    assert row.observed_lines == 9
    assert row.observed_groups == [true, true]
    assert row.final_groups == [true, true]
    assert [%{pages: [false, false]}, %{pages: [true, true]}] = row.evidence_timeline
    refute Map.has_key?(row, :frames)
    assert row.response_shape.answer_marker
    refute Map.has_key?(row, :visible)
    assert row.input == 200
    assert row.matched == 2
    assert_in_delta row.usd, 0.002, 0.000001
    assert_received {:request_root, root}
    refute File.exists?(root)
  end

  test "no second provider request once the suite allowance is spent", ctx do
    row = Probe.run(ctx.files, ctx.q, 0.001)
    assert row.requests == 1
    assert row.status == :error
    refute row.passed
  end

  test "malformed answer reports shape without saving its content", ctx do
    Application.put_env(:llm, :venice_post, fn _, _ ->
      message = %{"role" => "assistant", "content" => "A prose response"}

      {:ok,
       %{
         status: 200,
         body: %{
           "choices" => [%{"message" => message}],
           "cost" => %{"usd" => 0.001},
           "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 3}
         }
       }}
    end)

    row = Probe.run(ctx.files, ctx.q, 0.25)
    assert row.status == :invalid_format
    assert row.response_shape.lines == 1
    assert row.observed_groups == [false, false]
    refute row.response_shape.single_token
    assert row.response_shape.visible_chars == 16
    refute Jason.encode!(row) =~ "A prose response"
  end

  test "function instructions specify bare name without changing strict grading" do
    {_, cases} = Groundside.load!()
    q = Enum.find(cases, &(&1["id"] == "groundside_003"))
    prompt = Groundside.question(q)
    assert prompt =~ "Omit the module prefix"
    refute prompt =~ "entry_path"
    loc = "apps/spacenova/lib/spacenova/story/groundside.ex:33"
    seen = MapSet.new([loc])
    refute Groundside.grade(q, "ANSWER Groundside.entry_path/1\nCITE #{loc}", seen).passed
    assert Groundside.grade(q, "ANSWER entry_path/1\nCITE #{loc}", seen).passed
  end
end
