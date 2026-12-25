defmodule Llm.RelatedContext do
  @moduledoc """
  The `RELATED CONTEXT` prompt section: which files relate to the current one,
  and the contracts of the functions it calls in each.

  For each related file the model gets the contracts of the functions the
  current file calls there: the `@spec` when one exists, otherwise the function
  head. Bodies are left out; the model reads a file when it needs one.

  Two halves, and both used to live in `apps/editor_web`:

    * discovery and analysis (`specs/3`, `reason/2`, `functions/2`) -- which
      files relate to this one and how
    * formatting (`format/2`, `contract_lines/1`) -- rendering that into the
      prompt section

  The editor supplies its own file list, because the related-files tab bar
  lets the user include and exclude files by hand; `specs/3` is for callers
  with no tab bar, and discovers the list with
  `Llm.ContextBuilder.related_file_paths_for_refactor/4`.

  Everything here is pure apart from reading the files it is told about, which
  is why it can live in `apps/llm` and serve a Mix task as well as a LiveView.
  `EditorWeb.RelatedContext` and the related-file helpers on
  `EditorWeb.EditorLlm` delegate here.
  """

  @groups [
    {"uses", "Dependencies (current file uses these)"},
    {"used by", "Consumers (these use the current file)"},
    {"uses/used by", "Bidirectional (tightly coupled)"},
    {"test/template", "Tests & Templates"},
    {"related", "Other files you included"}
  ]

  @max_files_per_group 8
  @max_contracts_per_file 8
  @max_discovered_files 10

  @type function_info :: %{
          optional(:name) => String.t(),
          optional(:spec) => String.t() | nil,
          optional(:head) => String.t()
        }

  @type related_spec :: %{
          required(:path) => String.t(),
          optional(:relationship) => String.t(),
          optional(:functions) => [function_info()]
        }

  @type related_function :: %{
          name: String.t(),
          kind: String.t(),
          spec: String.t() | nil,
          head: String.t(),
          start_line: pos_integer(),
          end_line: pos_integer()
        }

  # ---------------------------------------------------------------------------
  # Discovery
  # ---------------------------------------------------------------------------

  @doc """
  Related-file specs for `selected_file`, discovered rather than supplied.

  This is the headless equivalent of the editor's related-files tab bar: it
  finds candidate paths with `Llm.ContextBuilder.related_file_paths_for_refactor/4`,
  classifies each one with `reason/2`, and attaches the public contracts the
  selected file actually calls there.

  `question` steers discovery -- module names in it are treated as targets --
  so pass the objective. Returns `[]` for anything it cannot read.
  """
  @spec specs(String.t() | nil, String.t(), String.t()) :: [related_spec()]
  def specs(selected_file, question, root)
      when is_binary(selected_file) and is_binary(question) and is_binary(root) do
    with true <- File.regular?(selected_file),
         {:ok, content} <- File.read(selected_file) do
      selected_file
      |> Llm.ContextBuilder.related_file_paths_for_refactor(content, question, root)
      |> Enum.reject(&(Path.expand(&1) == Path.expand(selected_file)))
      |> Enum.take(@max_discovered_files)
      |> Enum.map(&spec_for(selected_file, &1))
      |> Enum.reject(&(&1.functions == [] and &1.relationship == "related"))
    else
      _unreadable -> []
    end
  end

  def specs(_selected_file, _question, _root), do: []

  @doc "One related-file spec: its relationship to `selected_file` and the contracts called there."
  @spec spec_for(String.t(), String.t()) :: related_spec()
  def spec_for(selected_file, path) when is_binary(selected_file) and is_binary(path) do
    %{
      path: path,
      relationship: reason(selected_file, path),
      included?: true,
      functions: public_contracts(selected_file, path)
    }
  end

  @doc """
  How `path` relates to `selected_path`: `"uses"`, `"used by"`,
  `"uses/used by"`, `"test/template"` or `"related"`.
  """
  @spec reason(String.t() | nil, String.t()) :: String.t()
  def reason(nil, _path), do: "related"

  def reason(selected_path, path) when is_binary(selected_path) and is_binary(path) do
    selected_analysis = file_analysis(selected_path)
    related_analysis = file_analysis(path)

    selected_uses_related? =
      Enum.any?(related_analysis.defined_modules, &(&1 in selected_analysis.referenced_modules))

    related_uses_selected? =
      Enum.any?(selected_analysis.defined_modules, &(&1 in related_analysis.referenced_modules))

    cond do
      selected_uses_related? and related_uses_selected? -> "uses/used by"
      selected_uses_related? -> "uses"
      related_uses_selected? -> "used by"
      convention_related?(selected_path, path) -> "test/template"
      true -> "related"
    end
  end

  def reason(_selected_path, _path), do: "related"

  @doc """
  The functions in `path` that `selected_path` actually calls, with specs and heads.

  Capped, de-duplicated by name and position, and empty for anything
  unreadable -- never raises.
  """
  @spec functions(String.t() | nil, String.t()) :: [related_function()]
  def functions(nil, _path), do: []

  def functions(selected_path, path) when is_binary(selected_path) and is_binary(path) do
    called_names = called_function_names(selected_path, path)

    path
    |> Llm.ContextBuilder.extract_function()
    |> Enum.map(fn function ->
      %{
        name: Map.get(function, :name, "[unknown]"),
        kind: Map.get(function, :kind, "def"),
        spec: Map.get(function, :spec),
        head: Map.get(function, :head, "[unknown]"),
        start_line: Map.get(function, :start_line, 1),
        end_line: Map.get(function, :end_line, 1)
      }
    end)
    |> Enum.reject(&(&1.name == "[unknown]"))
    |> Enum.filter(&MapSet.member?(called_names, &1.name))
    |> Enum.uniq_by(&{&1.name, &1.start_line, &1.end_line})
    |> Enum.take(@max_contracts_per_file)
  end

  def functions(_selected_path, _path), do: []

  @doc "`functions/2` filtered to the public ones -- what the prompt section shows."
  @spec public_contracts(String.t() | nil, String.t()) :: [map()]
  def public_contracts(nil, _path), do: []

  def public_contracts(selected_path, path) do
    selected_path
    |> functions(path)
    |> Enum.filter(&public?/1)
    |> Enum.map(fn function ->
      %{
        name: function.name,
        spec: function.spec,
        head: function.head,
        start_line: function.start_line,
        end_line: function.end_line
      }
    end)
  end

  @doc "True when `path` relates to `selected_path` by naming convention alone."
  @spec convention_related?(String.t(), String.t()) :: boolean()
  def convention_related?(selected_path, path)
      when is_binary(selected_path) and is_binary(path) do
    selected_basename = Path.basename(selected_path, Path.extname(selected_path))
    related_basename = Path.basename(path, Path.extname(path))

    related_basename in [
      selected_basename,
      "#{selected_basename}_test"
    ] or String.ends_with?(path, "/#{selected_basename}_test.exs")
  end

  # ---------------------------------------------------------------------------
  # Formatting
  # ---------------------------------------------------------------------------

  @doc "The prompt section, or `\"\"` when there is nothing to send."
  @spec format(String.t() | nil, [related_spec()]) :: String.t()
  def format(nil, _related_specs), do: ""
  def format(_selected_file, []), do: ""

  def format(selected_file, related_specs)
      when is_binary(selected_file) and is_list(related_specs) do
    by_relationship = Enum.group_by(related_specs, &Map.get(&1, :relationship, "related"))

    sections =
      @groups
      |> Enum.map(fn {relationship, label} ->
        format_group(Map.get(by_relationship, relationship, []), label)
      end)
      |> Enum.reject(&(&1 == ""))

    if sections == [] do
      ""
    else
      """
      === RELATED CONTEXT (pre-discovered by editor) ===
      Current file: #{selected_file}

      #{Enum.join(sections, "\n\n")}

      Signatures are the public contracts the current file calls in each file, found
      through AST analysis. Use them directly; read a file with editor_read_file only
      when you need a function body. Prioritize Dependencies and Consumers when
      judging the impact of a change.
      """
    end
  end

  @doc """
  One line per called function: its `@spec` if it has one, otherwise its head
  without the trailing `do`. Multi-clause functions appear once.
  """
  @spec contract_lines([function_info()]) :: [String.t()]
  def contract_lines(functions) when is_list(functions) do
    functions
    |> Enum.group_by(&Map.get(&1, :name), & &1)
    |> Enum.sort_by(fn {_name, clauses} -> first_index(functions, hd(clauses)) end)
    |> Enum.map(fn {_name, clauses} -> contract_line(clauses) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.take(@max_contracts_per_file)
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp file_analysis(path) do
    with true <- File.regular?(path),
         {:ok, content} <- File.read(path) do
      Llm.ContextBuilder.analyze_file(content)
    else
      _unreadable -> Llm.SourceAnalysis.analyze("")
    end
  end

  defp called_function_names(selected_path, related_path) do
    with true <- File.regular?(selected_path),
         {:ok, selected_content} <- File.read(selected_path) do
      related_modules =
        related_path
        |> file_analysis()
        |> Map.get(:defined_modules, [])
        |> MapSet.new()

      selected_content
      |> remote_calls()
      |> Enum.filter(fn %{module: module_name} ->
        MapSet.member?(related_modules, module_name)
      end)
      |> Enum.map(& &1.function)
      |> MapSet.new()
    else
      _unreadable -> MapSet.new()
    end
  end

  # Remote calls (`Mod.fun`), with aliases and `__MODULE__` resolved the
  # same way ContextBuilder resolves them. Never raises.
  defp remote_calls(content) when is_binary(content) do
    Llm.SourceAnalysis.analyze(content).remote_calls
  end

  defp public?(%{kind: kind}), do: kind in ["def", "defmacro", "defdelegate"]

  defp format_group([], _label), do: ""

  defp format_group(specs, label) do
    entries =
      specs
      |> Enum.take(@max_files_per_group)
      |> Enum.map_join("\n", &format_file/1)

    "#{label}:\n#{entries}"
  end

  defp format_file(%{path: path} = spec) do
    case spec |> Map.get(:functions, []) |> contract_lines() do
      [] -> "  - #{path}"
      lines -> "  - #{path}\n" <> Enum.map_join(lines, "\n", &("      " <> &1))
    end
  end

  defp contract_line(clauses) do
    case Enum.find_value(clauses, &present(Map.get(&1, :spec))) do
      nil -> clauses |> Enum.find_value(&present(Map.get(&1, :head))) |> strip_do()
      spec -> spec
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil

  defp strip_do(nil), do: nil

  defp strip_do(head) do
    head
    |> String.replace(~r/,\s*do:.*\z/s, "")
    |> String.replace(~r/\s+do\s*\z/, "")
  end

  defp first_index(functions, function) do
    Enum.find_index(functions, &(&1 == function)) || 0
  end
end
