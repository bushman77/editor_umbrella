defmodule Llm.Specs do
  @moduledoc """
  Extracts `@spec` attributes from Elixir source as structured data.

  Every public function in this umbrella carries a `@spec` -- the check in
  `LlmTest` enforces it -- so a project's specs are a complete, maintained
  description of what each function takes and returns. `Llm.SourceChunks`
  already keeps the signature inside each chunk's text, but as prose:
  `Llm.ContextPack.TermRetrieval` can only match the words in it. This module
  turns that text into something indexable.

  Pure and defensive: source that does not parse yields `[]` rather than
  raising, because an editor is usually looking at code mid-edit.

  ## Examples

      iex> [spec] = Llm.Specs.extract(~S'''
      ...> defmodule Repo do
      ...>   @spec fetch(String.t(), keyword()) :: {:ok, map()} | :error
      ...>   def fetch(id, opts), do: {:ok, %{id: id, opts: opts}}
      ...> end
      ...> ''')
      iex> {spec.module, spec.name, spec.arity}
      {Repo, :fetch, 2}
      iex> {spec.args, spec.return}
      {["String.t()", "keyword()"], "{:ok, map()} | :error"}
  """

  @typedoc """
  One `@spec`, with its argument and return types rendered back to source
  text. `module` is nil for a spec written outside any `defmodule`.
  """
  @type t :: %{
          module: module() | nil,
          name: atom(),
          arity: non_neg_integer(),
          args: [String.t()],
          return: String.t(),
          line: pos_integer()
        }

  @doc """
  Every `@spec` in `source`, in the order they appear.

  A function with several spec clauses yields one entry per clause, so
  `name`/`arity` are not unique.

      iex> Llm.Specs.extract("not valid elixir ===")
      []
  """
  @spec extract(String.t()) :: [t()]
  def extract(source) when is_binary(source) do
    case Code.string_to_quoted(source, columns: false) do
      {:ok, ast} -> collect(ast)
      {:error, _reason} -> []
    end
  end

  def extract(_source), do: []

  @doc """
  The specs in `source` for one function name, across all its clauses.

      iex> source = "@spec a(integer()) :: integer()\\n@spec b(atom()) :: atom()"
      iex> source |> Llm.Specs.for_name(:a) |> Enum.map(& &1.return)
      ["integer()"]
  """
  @spec for_name(String.t(), atom()) :: [t()]
  def for_name(source, name) when is_binary(source) and is_atom(name) do
    source |> extract() |> Enum.filter(&(&1.name == name))
  end

  # ---------------------------------------------------------------------------
  # Walking
  # ---------------------------------------------------------------------------

  # `defmodule` nests, so the walk carries a stack and pops on the way out.
  # `Macro.traverse/4` is what gives us the exit callback that `prewalk` lacks.
  defp collect(ast) do
    {_ast, {specs, _stack}} =
      Macro.traverse(ast, {[], []}, &enter/2, &leave/2)

    Enum.reverse(specs)
  end

  defp enter({:defmodule, _meta, [alias_ast | _rest]} = node, {specs, stack}) do
    {node, {specs, [module_name(alias_ast, stack) | stack]}}
  end

  defp enter({:@, meta, [{:spec, _spec_meta, [definition]}]} = node, {specs, stack}) do
    case parse(definition, meta, stack) do
      {:ok, spec} -> {node, {[spec | specs], stack}}
      :error -> {node, {specs, stack}}
    end
  end

  defp enter(node, acc), do: {node, acc}

  defp leave({:defmodule, _meta, _args} = node, {specs, [_popped | rest]}) do
    {node, {specs, rest}}
  end

  defp leave(node, acc), do: {node, acc}

  # Nested modules concatenate onto the enclosing one, the way Elixir does.
  defp module_name({:__aliases__, _meta, parts}, []) when is_list(parts) do
    Module.concat(parts)
  end

  defp module_name({:__aliases__, _meta, parts}, [parent | _rest]) when is_list(parts) do
    Module.concat([parent | parts])
  end

  defp module_name(_other, [parent | _rest]), do: parent
  defp module_name(_other, []), do: nil

  # ---------------------------------------------------------------------------
  # Parsing one spec
  # ---------------------------------------------------------------------------

  # `@spec name(args) :: return when guards` wraps the whole thing in :when.
  defp parse({:when, _meta, [definition, _guards]}, meta, stack) do
    parse(definition, meta, stack)
  end

  defp parse({:"::", _meta, [head, return]}, meta, stack) do
    case head do
      {name, _head_meta, args} when is_atom(name) ->
        args = arg_list(args)

        {:ok,
         %{
           module: List.first(stack),
           name: name,
           arity: length(args),
           args: Enum.map(args, &to_source/1),
           return: to_source(return),
           line: Keyword.get(meta, :line, 1)
         }}

      _other ->
        :error
    end
  end

  defp parse(_definition, _meta, _stack), do: :error

  # `@spec name :: t` is legal for zero arity, and quotes its head as
  # `{name, meta, nil}` rather than with an empty argument list. Anything that
  # is not a list is no arguments -- never one argument called nil.
  defp arg_list(args) when is_list(args), do: args
  defp arg_list(_context), do: []

  defp to_source(ast), do: Macro.to_string(ast)
end
