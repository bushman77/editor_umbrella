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
    ".html" => "html",
    ".cs" => "csharp",
    ".csx" => "csharp",
    ".fs" => "fsharp",
    ".py" => "python",
    ".pyi" => "python",
    ".rs" => "rust",
    ".c" => "c",
    ".h" => "c",
    ".cc" => "cpp",
    ".cpp" => "cpp",
    ".cxx" => "cpp",
    ".hpp" => "cpp",
    ".hh" => "cpp",
    ".hxx" => "cpp",
    ".cu" => "cuda",
    ".go" => "go",
    ".java" => "java",
    ".kt" => "kotlin",
    ".kts" => "kotlin",
    ".sh" => "bash",
    ".bash" => "bash",
    ".zsh" => "zsh",
    ".ps1" => "powershell",
    ".sql" => "sql",
    ".rb" => "ruby",
    ".lua" => "lua",
    ".php" => "php",
    ".swift" => "swift",
    ".erl" => "erlang",
    ".hrl" => "erlang",
    ".vue" => "vue",
    ".svelte" => "svelte",
    ".glsl" => "glsl",
    ".vert" => "glsl",
    ".frag" => "glsl",
    ".comp" => "glsl",
    ".hlsl" => "hlsl",
    ".wgsl" => "wgsl",
    ".gd" => "gdscript",
    ".cmake" => "cmake"
  }
  @named %{
    "Makefile" => "makefile",
    "Dockerfile" => "dockerfile",
    "CMakeLists.txt" => "cmake",
    "go.mod" => "gomod",
    "Gemfile" => "ruby"
  }
  @indexed Map.merge(@code, %{
             ".json" => "json",
             ".md" => "markdown",
             ".toml" => "toml",
             ".yaml" => "yaml",
             ".yml" => "yaml",
             ".csproj" => "xml",
             ".fsproj" => "xml",
             ".props" => "xml",
             ".targets" => "xml",
             ".xml" => "xml",
             ".sln" => "text",
             ".gradle" => "groovy",
             ".uproject" => "json",
             ".uplugin" => "json"
           })
  @search Enum.sort(Map.keys(@indexed) ++ ~w(.txt .jsonc .lock))

  @spec code?(String.t()) :: boolean()
  def code?(path), do: Map.has_key?(@code, extension(path))

  @spec indexable?(String.t()) :: boolean()
  def indexable?(path),
    do: Map.has_key?(@named, Path.basename(path)) or Map.has_key?(@indexed, extension(path))

  @spec search_extensions() :: [String.t()]
  def search_extensions, do: @search

  @spec language(String.t(), String.t()) :: String.t()
  def language(path, default \\ "text"),
    do: Map.get(@named, Path.basename(path)) || Map.get(@indexed, extension(path), default)

  defp extension(path), do: path |> Path.extname() |> String.downcase()
end
