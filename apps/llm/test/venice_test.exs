defmodule Llm.VeniceTest do
  use ExUnit.Case, async: false

  setup do
    key = System.get_env("VENICE_API_KEY")

    keys = [
      :backend,
      :enabled,
      :venice_model,
      :venice_post,
      :venice_context,
      :venice_output,
      :venice_limit_cents
    ]

    original = for k <- keys, do: {k, Application.fetch_env(:llm, k)}

    on_exit(fn ->
      if key, do: System.put_env("VENICE_API_KEY", key), else: System.delete_env("VENICE_API_KEY")

      for {k, value} <- original do
        case value do
          {:ok, v} -> Application.put_env(:llm, k, v)
          :error -> Application.delete_env(:llm, k)
        end
      end
    end)

    System.put_env("VENICE_API_KEY", "test-only")
    Application.put_env(:llm, :enabled, true)
    Application.put_env(:llm, :backend, :venice)
    Application.put_env(:llm, :venice_model, "test-model")
    Application.put_env(:llm, :venice_post, fn _, _ -> {:error, :unexpected_request} end)
    :ok
  end

  test "remote context overrides the local profile and respects explicit options" do
    Application.put_env(:llm, :venice_context, 131_072)
    Application.put_env(:llm, :venice_output, 8192)
    assert Llm.Budget.context_budget() == 120_259
    assert Llm.Budget.context_budget(context_size: 65_536) == 56_034
    assert Llm.Client.default_max_tokens() == 8192
    Application.put_env(:llm, :backend, :http)
    assert Llm.Venice.setting(:max_tokens, 777) == 777
  end

  test "spend is cumulative and blocks the next HTTP request only in this run" do
    Application.put_env(:llm, :venice_limit_cents, 25)
    owner = self()

    Application.put_env(:llm, :venice_post, fn _, _ ->
      send(owner, :posted)
      body = %{"choices" => [%{}], "cost" => %{"usd" => 0.125}}
      {:ok, %{status: 200, body: body}}
    end)

    Llm.VeniceRun.track(fn ->
      assert {:ok, _} = Llm.Venice.request(%{})
      assert {:ok, _} = Llm.Venice.request(%{})
      assert {:error, :venice_spend_limit} = Llm.Venice.request(%{})
    end)

    assert_received :posted
    assert_received :posted
    refute_received :posted
    assert :ok = Llm.VeniceRun.track(fn -> Llm.VeniceRun.allow() end)
  end

  test "unknown pricing prevents further paid requests and cleanup survives raises" do
    assert_raise RuntimeError, fn ->
      Llm.VeniceRun.track(fn ->
        Llm.VeniceRun.record(%{})
        assert {:error, :venice_cost_unknown} = Llm.VeniceRun.allow()
        raise "test cleanup"
      end)
    end

    assert :ok = Llm.VeniceRun.allow()
  end

  test "summary includes final inference and detects repeated reads" do
    previous = :logger.get_module_level(Llm.VeniceRun)

    on_exit(fn ->
      case previous do
        [] -> :logger.unset_module_level(Llm.VeniceRun)
        [{Llm.VeniceRun, level}] -> :logger.set_module_level(Llm.VeniceRun, level)
      end
    end)

    :ok = :logger.set_module_level(Llm.VeniceRun, :info)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        Llm.VeniceRun.track(fn ->
          body = %{
            "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 3},
            "cost" => %{"usd" => 0.001}
          }

          Llm.VeniceRun.record(body)
          for _ <- 1..2, do: Llm.VeniceRun.tool("editor_read_file", %{"path" => "sample"})
          Llm.VeniceRun.compacted()
          Llm.VeniceRun.finalizing(24)
          Llm.VeniceRun.record(body)
        end)
      end)

    assert log =~ "requests=2 tools=2 repeated_reads=1"
    assert log =~ "compactions=1 input=40 output=6"
    assert log =~ "reported_usd=0.002000000"
    assert log =~ "termination=round_limit"
  end

  test "no local runtime or local tokenizer is needed" do
    assert Llm.ready?()
    refute Llm.TokenCount.exact_available?()

    refute Enum.any?(Llm.Application.child_specs(), fn {mod, _} ->
             mod in [Llm.LlamaServer, Llm.CppModel]
           end)

    System.delete_env("VENICE_API_KEY")
    assert {:error, :missing_venice_api_key} = Llm.chat("hello")
  end

  test "forwards tools and parses the remote function call" do
    owner = self()

    Application.put_env(:llm, :venice_post, fn url, opts ->
      send(owner, {url, opts})
      function = %{"name" => "lookup", "arguments" => "{}"}
      call = %{"id" => "abc", "type" => "function", "function" => function}
      message = %{"role" => "assistant", "content" => nil, "tool_calls" => [call]}
      {:ok, %{status: 200, body: %{"choices" => [%{"message" => message}]}}}
    end)

    tools = [%{type: "function", function: %{name: "lookup"}}]

    assert {:ok, %{tool_calls: [%{name: "lookup"}]}} =
             Llm.client().chat_completion([%{role: "user", content: "find"}], tools: tools)

    assert_received {"https://api.venice.ai/api/v1/chat/completions", opts}
    assert opts[:auth] == {:bearer, "test-only"}
    assert opts[:json].model == "test-model"
    assert opts[:json].tools == tools
    refute opts[:redirect]
  end

  test "does not expose remote errors or fall back to local inference" do
    Application.put_env(:llm, :venice_post, fn _, _ ->
      {:ok, %{status: 401, body: "private details"}}
    end)

    assert {:error, {:venice_http_error, 401}} = Llm.chat("hello")
  end
end
