defmodule Llm.ReviewCitations do
  @moduledoc "Recognize explicit locations only. Never infer a file from a preceding sentence."

  @extensions ~w(ex exs erl hrl cs fs fsx py rs js jsx mjs cjs ts tsx c h cc cpp hpp go java kt kts scala rb php swift sh bash sql html htm css scss json jsonc toml yaml yml xml md markdown heex eex mix lock txt conf ini csproj fsproj sln)
  @extension_pattern Enum.join(@extensions, "|")
  @ref Regex.compile!(
         "([a-zA-Z0-9_./-]+\\.(?:#{@extension_pattern}))`?[ \\t]*(?::[ \\t]*|(?:\\([ \\t]*)?lines?[ \\t]+)~?(\\d{1,8}\\b(?:[ \\t]*[-–][ \\t]*\\d{1,8}\\b)?(?:[ \\t]*,[ \\t]*\\d{1,8}\\b(?:[ \\t]*[-–][ \\t]*\\d{1,8}\\b)?)*)",
         "iu"
       )

  @spec scan(String.t()) :: [[String.t()]]
  def scan(text) do
    for [_, path, numbers] <- Regex.scan(@ref, text),
        range <- String.split(numbers, ",") do
      value = String.replace(range, ~r/[ \t]/, "") |> String.replace("–", "-")
      [path <> ":" <> value, path | String.split(value, "-")]
    end
  end

  @doc "Accept a final checkpoint only with an explicit objective, exact path and full observed line."
  @spec checkpoints(String.t(), map()) :: map()
  def checkpoints(text, state) do
    text
    |> String.split("\n")
    |> Enum.reduce(state.checked, fn row, checked ->
      with [_, id, path, number, raw] <-
             Regex.run(
               ~r/^\s*(?:- )?\[O([1-8])\]\s+`?([\w.\/-]+):([1-9]\d{0,7})`?\s*\|\s*(.+)$/u,
               row
             ),
           i = String.to_integer(id),
           true <- i <= length(state.plan) and not Map.has_key?(checked, i),
           n = String.to_integer(number),
           quote = String.trim(raw),
           true <- String.length(quote) in 5..300,
           true <- state.lines[{path, n}] == :crypto.hash(:sha256, quote) do
        Map.put(checked, i, %{"objective" => i, "path" => path, "line" => n, "quote" => quote})
      else
        _ -> checked
      end
    end)
  end
end
