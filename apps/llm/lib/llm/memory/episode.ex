defmodule Llm.Memory.Episode do
  @moduledoc """
  One recorded agent run. The unit of episodic memory: what was asked,
  in which workspace, at what git state, with what outcome.
  """

  @enforce_keys [:id, :workspace_root, :objective, :outcome, :recorded_at]

  defstruct [
    :id,
    :workspace_root,
    :objective,
    :outcome,
    :branch,
    :commit,
    :dirty?,
    :result_excerpt,
    :recorded_at
  ]

  @type outcome :: :answered | :unverified | :error
  @type t :: %__MODULE__{
          id: String.t(),
          workspace_root: String.t(),
          objective: String.t(),
          outcome: outcome(),
          branch: String.t() | nil,
          commit: String.t() | nil,
          dirty?: boolean() | nil,
          result_excerpt: String.t() | nil,
          recorded_at: DateTime.t()
        }
end
