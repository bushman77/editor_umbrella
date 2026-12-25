defmodule Llm.Eval.Questions do
  @moduledoc """
  Ground-truth evaluation questions for editor_umbrella.

  Every `expect` string was verified against the actual source (main @ 4c55a9b
  plus the agent extraction of 2026-12). Scoring is containment: the string
  must appear (case-insensitive) in the retrieved evidence (retrieval arm) or
  the final answer (e2e arm). `kind` buckets questions the way the
  retrieval-plan doc prescribes; `manual: true` questions are recorded but
  not auto-scored.
  """
  @spec all() :: [map()]
  def all do
    [
      q(
        "loc_01",
        :location,
        "Where is the multi-round tool loop that drives editor tools against the LLM?",
        ["tool_loop.ex", "Llm.ToolLoop"]
      ),
      q(
        "loc_02",
        :location,
        "How does the system stop a single tool result from overflowing the context window?",
        ["budget.ex", "tool_result_char_limit"]
      ),
      q(
        "loc_03",
        :location,
        "How is the first request's budget split between history, open buffers and retrieved snippets?",
        ["first_request_allocation"]
      ),
      q(
        "loc_04",
        :location,
        "Where are editor tool calls validated, scoped to the workspace and dispatched?",
        ["tool_router.ex"]
      ),
      q(
        "loc_05",
        :location,
        "How are Elixir files parsed into modules, functions and references without creating atoms?",
        ["source_analysis.ex", "static_atoms_encoder"]
      ),
      q(
        "loc_06",
        :location,
        "Where is per-function source chunking that spans docs and spec through the last clause?",
        ["source_chunks.ex"]
      ),
      q("loc_07", :location, "How are LLM conversations persisted across restarts?", [
        "conversation_store.ex",
        "dets"
      ]),
      q("loc_08", :location, "How are earlier conversation turns replayed into new requests?", [
        "conversation_history.ex"
      ]),
      q(
        "loc_09",
        :location,
        "Where are llama-server responses parsed and leaked reasoning stripped?",
        ["model_output.ex", "strip_reasoning"]
      ),
      q(
        "loc_10",
        :location,
        "How does the system stop the model looping on repeated check-mark output?",
        ["collapse_repetition"]
      ),
      q(
        "loc_11",
        :location,
        "Which module counts tokens exactly via llama-server /tokenize with a cache?",
        ["token_count.ex"]
      ),
      q(
        "loc_12",
        :location,
        "How are model profiles switched at runtime without editing config?",
        ["profiles.ex", "settings.ex"]
      ),
      q(
        "loc_13",
        :location,
        "Where is the llama-server process lifecycle managed, including restart and port wait?",
        ["llama_server.ex"]
      ),
      q(
        "loc_14",
        :location,
        "How does project file discovery avoid build output, secrets and huge files?",
        ["project_files.ex"]
      ),
      q(
        "loc_15",
        :location,
        "Where is the database-backed project index storing modules, functions and references?",
        ["project_index.ex"]
      ),
      q(
        "loc_16",
        :location,
        "How are @spec attributes parsed into structured data without re-parsing files?",
        ["specs.ex"]
      ),
      q(
        "loc_17",
        :location,
        "How does the model continue reading a file after a truncated tool result?",
        ["next_line", "start_line"]
      ),
      q(
        "loc_18",
        :location,
        "Where is the OpenAI-compatible completion request built and sent over HTTP?",
        ["client.ex"]
      ),
      q(
        "loc_19",
        :location,
        "Where does the headless agent engine assemble its system and user messages?",
        ["agent/runner.ex", "Llm.Agent.Runner"]
      ),
      q(
        "loc_20",
        :location,
        "Which behaviour names the seam between the HTTP and in-process LLM backends?",
        ["client_behaviour.ex", "Llm.ClientBehaviour"]
      ),
      q(
        "loc_21",
        :location,
        "How is an image attached to a request and budgeted for the vision projector?",
        ["vision.ex"]
      ),
      q(
        "loc_22",
        :location,
        "How are related files of the current file discovered through AST analysis?",
        ["related.ex", "uses/used by"]
      ),
      q(
        "type_01",
        :type_shaped,
        "Which function returns the token count a list of tool schemas occupies in every request?",
        ["tools_tokens"]
      ),
      q(
        "type_02",
        :type_shaped,
        "Which function computes the character limit for a single tool result?",
        ["tool_result_char_limit"]
      ),
      q(
        "type_03",
        :type_shaped,
        "Which function measures the total token size of a whole chat request?",
        ["request_tokens"]
      ),
      q(
        "type_04",
        :type_shaped,
        "Which function estimates tokens from text when the tokenizer is unavailable?",
        ["estimate_tokens"]
      ),
      q(
        "behav_01",
        :intent_shaped,
        "What happens when a tool call fails — how is the model kept from guessing?",
        ["annotate_tool_result"]
      ),
      q(
        "behav_02",
        :intent_shaped,
        "How is the prompt cache kept stable so llama-server reuses the prefix between rounds?",
        ["runner.ex", "system_message"]
      ),
      q("rel_01", :relationship, "Which modules consume Llm.Budget for their sizing decisions?", [
        "tool_loop",
        "token_count",
        "runner"
      ]),
      q(
        "none_01",
        :no_answer,
        "Where does the editor implement distributed consensus for multi-user editing?",
        [],
        manual: true
      ),
      q("stale_01", :stale, "Where is the OpenCode ACP agent integration in the llm app?", [],
        manual: true,
        note:
          "Ground truth: removed in commit d79a171. Correct behavior: report it no longer exists."
      )
    ]
  end

  defp q(id, kind, question, expect, opts \\ []) do
    %{
      id: id,
      kind: kind,
      question: question,
      expect: expect,
      manual?: Keyword.get(opts, :manual, false),
      note: Keyword.get(opts, :note)
    }
  end
end
