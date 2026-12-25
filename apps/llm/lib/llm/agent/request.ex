defmodule Llm.Agent.Request do
  @moduledoc """
  Everything the agent engine needs, collected by the caller.

  No socket assigns, no editor-app calls: this struct is buildable from a
  LiveView, a Mix task, or any other client. The caller owns collection
  (open buffers, git status, the related-context section); the runner owns
  prompt construction, budgeting, the tool loop and conversation recording.
  """

  @enforce_keys [:objective, :workspace_root]

  defstruct [
    :objective,
    :workspace_root,
    :selected_file,
    :git_status,
    :related_files,
    :related_overrides,
    :related_context,
    :open_buffers,
    :conversation_id,
    :image,
    :policy,
    :max_rounds,
    :max_tokens
  ]

  @type git_status :: %{
          required(:branch) => String.t(),
          required(:dirty?) => boolean(),
          required(:dirty_files) => [%{path: String.t(), status: String.t()}]
        }

  @type open_buffer :: %{
          required(:path) => String.t(),
          required(:content) => String.t(),
          required(:in_focus?) => boolean(),
          required(:byte_size) => non_neg_integer(),
          required(:opened_at) => term()
        }

  @type policy :: :read_only | :guarded | :trusted

  @type t :: %__MODULE__{
          objective: String.t(),
          workspace_root: String.t(),
          selected_file: String.t() | nil,
          git_status: git_status() | nil,
          related_files: [String.t()] | nil,
          related_overrides: %{String.t() => boolean()},
          related_context: String.t() | nil,
          open_buffers: [open_buffer()] | nil,
          conversation_id: String.t() | nil,
          image: String.t() | nil,
          policy: policy(),
          max_rounds: pos_integer() | nil,
          max_tokens: pos_integer() | nil
        }
end
