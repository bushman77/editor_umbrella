defmodule Llm.SourceTypes do
  @moduledoc "Shared file types for editor search, project memory and prompt context."

  @code %{
    ".ex" => "elixir",
    ".exs" => "elixir",
    ".heex" => "heex",
    ".eex" => "eex",
    ".js" => "javascript",
    ".mjs" => "javascript",
    ".cjs" => "javascript",
    ".jsx" => "jsx",
    ".ts" => "typescript",
    ".mts" => "typescript",
    ".cts" => "typescript",
    ".tsx" => "tsx",
    ".css" => "css",
    ".html" => "html"
  }
  @indexed Map.merge(@code, %{".json" => "json", ".md" => "markdown"})
  @search Enum.sort(Map.keys(@indexed) ++ ~w(.txt .jsonc .lock .toml .yml .yaml))

  @spec code?(String.t()) :: boolean()
  def code?(path), do: Map.has_key?(@code, Path.extname(path))

  @spec indexable?(String.t()) :: boolean()
  def indexable?(path), do: Map.has_key?(@indexed, Path.extname(path))

  @spec search_extensions() :: [String.t()]
  def search_extensions, do: @search

  @spec language(String.t(), String.t()) :: String.t()
  def language(path, default \\ "text"), do: Map.get(@indexed, Path.extname(path), default)
end
