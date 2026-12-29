defmodule Llm.VeniceLengthTest do
  use ExUnit.Case, async: false

  defmodule Client do
    def chat_completion(_messages, opts) do
      if opts[:tools] do
        send(self(), :tool_round)
        {:error, {:reasoning_only, "length"}}
      else
        send(self(), {:final, opts[:max_tokens]})
        Process.get(:final_result, {:ok, %{content: "Recovered", tool_calls: []}})
      end
    end
  end

  setup do
    backend = Application.fetch_env(:llm, :backend)

    env =
      for key <- ~w(VENICE_RECOVER_LENGTH VENICE_FINAL_MAX_OUTPUT VENICE_BONSAI_PORT),
          do: {key, System.get_env(key)}

    on_exit(fn ->
      for {key, value} <- env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      case backend do
        {:ok, value} -> Application.put_env(:llm, :backend, value)
        :error -> Application.delete_env(:llm, :backend)
      end
    end)

    Application.put_env(:llm, :backend, :venice)
    System.delete_env("VENICE_BONSAI_PORT")
    System.delete_env("VENICE_RECOVER_LENGTH")
    System.put_env("VENICE_FINAL_MAX_OUTPUT", "4096")
    :ok
  end

  defp review do
    Llm.ToolLoop.run([%{role: "user", content: "Review counter"}],
      client: Client,
      tools: [],
      investigate: "Review counter",
      max_tokens: 1024,
      max_tool_rounds: 6,
      token_counter: &Llm.Budget.estimate_tokens/1
    )
  end

  test "default returns local coverage without another request" do
    assert {:ok, report} = review()
    assert report =~ "Incomplete review"
    assert_received :tool_round
    refute_received {:final, _}
  end

  test "explicit recovery uses one tool-free final call" do
    System.put_env("VENICE_RECOVER_LENGTH", "1")
    assert {:ok, "Recovered"} = review()
    assert_received :tool_round
    refute_received :tool_round
    assert_received {:final, 4096}
    refute_received {:final, _}
  end

  test "a second exhaustion returns coverage without looping" do
    System.put_env("VENICE_RECOVER_LENGTH", "1")
    Process.put(:final_result, {:error, {:reasoning_only, "length"}})
    assert {:ok, report} = review()
    assert report =~ "Incomplete review"
    assert_received {:final, _}
    refute_received {:final, _}
  end
end
