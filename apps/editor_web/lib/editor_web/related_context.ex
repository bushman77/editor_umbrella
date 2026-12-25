defmodule EditorWeb.RelatedContext do
  @moduledoc """
  Formats the related-files tab bar into the `RELATED CONTEXT` prompt section.

  Moved to `Llm.RelatedContext`, which also gained the discovery half so a
  client with no tab bar can build the same section; this remains as the
  editor-facing name and delegates there.

  Callers still pass the selected file and the related-file specs built by
  `EditorWeb.EditorLlm.related_file_specs/1`, which honours the include and
  exclude toggles in the tab bar.
  """

  @type function_info :: Llm.RelatedContext.function_info()
  @type related_spec :: Llm.RelatedContext.related_spec()

  @doc "The prompt section, or `\"\"` when there is nothing to send."
  @spec format(String.t() | nil, [related_spec()]) :: String.t()
  defdelegate format(selected_file, related_specs), to: Llm.RelatedContext

  @doc """
  One line per called function: its `@spec` if it has one, otherwise its head
  without the trailing `do`. Multi-clause functions appear once.
  """
  @spec contract_lines([function_info()]) :: [String.t()]
  defdelegate contract_lines(functions), to: Llm.RelatedContext
end
