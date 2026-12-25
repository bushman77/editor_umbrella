defmodule Llm.Agent.Intent do
  @moduledoc """
  Task-category contracts appended to the user message. Verbatim port from
  EditorWeb.EditorLlm (main @ 4c55a9b). Pure: question text in, contract
  text out.
  """

  @spec contract(String.t(), String.t() | nil) :: String.t()
  def contract(question, selected_file) do
    normalized = String.downcase(question)

    cond do
      review_question?(normalized) and is_binary(selected_file) ->
        """
        Review request contract:
        - The user is asking you to review the current file: #{selected_file}.
        - Do not ask which file to review.
        - Read the file first if you haven't already.
        - Lead with concrete findings, risks, or bugs. If none are visible, say that clearly.
        - Do not summarize the file structure. Review it for correctness issues, risky runtime behavior, confusing structure, dead code, missing error handling, boundary problems, and maintainability concerns.
        - If the full file is not present in context, read it with editor_read_file first.
        """

      refactor_question?(normalized) ->
        """
        Refactor output contract:
        - Return only changed functions/docs or a unified diff.
        - Do not return the whole module or whole file.
        - Do not include module wrappers such as `defmodule ... do` or a final module `end`.
        - Do not include placeholder comments such as `# ... other code ...`.
        - If no safe code change is needed, respond exactly with: No code changes needed.
        """

      implementation_question?(normalized) ->
        """
        Implementation request contract:
        - Distinguish existing code from proposed code.
        - Before saying a function or module already exists, verify it appears in the provided context or read the file.
        - Do not invent APIs that are not visible in the provided context.
        - For PubSub/event wiring, identify the existing event producer and the existing subscriber/consumer.
        - If showing code, show only the exact changed function/callback, capped at 60 lines total.
        - Do not start a code block with `defmodule` unless creating a brand-new module.
        """

      true ->
        ""
    end
  end

  defp review_question?(question) do
    Regex.match?(~r/\b(review|check|audit|look over)\b/, question)
  end

  defp refactor_question?(question) do
    Enum.any?(~w(refactor rewrite clean up improve restructure), &String.contains?(question, &1))
  end

  defp implementation_question?(question) do
    Regex.match?(
      ~r/\b(how can|how do|implement|add|include|wire|connect|notify|broadcast|when|on join)\b/,
      question
    )
  end
end
