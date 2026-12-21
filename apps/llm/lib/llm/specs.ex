defmodule Llm.Specs do
  @moduledoc """
  Splits the source text of an `@spec` into its argument and return types.

  `Llm.SourceAnalysis` already finds every spec in a file and keeps its
  source text on `symbol.spec`, so this does not parse files: it takes that
  text and makes it indexable. The caller already knows the module, which is
  why nothing here reports one.

  `@callback` and `@macrocallback` share the grammar and are read too --
  `symbol.spec` carries their text for behaviour symbols -- and `kind` says
  which was written. A callback is a function you must implement rather than
  one you can call, so an index will usually want to tell them apart.

  Text, not AST, on purpose. `Llm.SourceAnalysis` parses with a
  `static_atoms_encoder` so that scanning any number of projects cannot fill
  the atom table, which leaves `{:ok, map()}` quoted as `{"ok", ...}` --
  rendering that back through `Macro.to_string/1` would print `{"ok", map()}`
  and quietly corrupt every type containing an atom. Reading the source text
  keeps the types exactly as written, which is also what you would want to
  show someone.

  Types come back verbatim, so `String.t()` and `binary()` are different
  strings even though they are the same type. Normalising is a job for
  whatever builds the index. Named arguments lose their names:
  `name :: String.t()` is recorded as the type, since that is what gets
  indexed and the name is still in `symbol.spec` for anyone who wants it.

  ## Examples

      iex> {:ok, spec} = Llm.Specs.parse("@spec fetch(String.t(), keyword()) :: {:ok, map()} | :error")
      iex> {spec.name, spec.arity}
      {"fetch", 2}
      iex> {spec.args, spec.return}
      {["String.t()", "keyword()"], "{:ok, map()} | :error"}
  """

  @typedoc "One parsed `@spec`. Names are strings, as everywhere in analysis."
  @type t :: %{
          kind: :spec | :callback | :macrocallback,
          name: String.t(),
          arity: non_neg_integer(),
          args: [String.t()],
          return: String.t()
        }

  # `::` and `,` also occur inside these, so splitting has to count depth.
  # `<<_::8>>` is the one that bites: a bitstring type contains `::`.
  @openers %{"(" => ")", "[" => "]", "{" => "}"}
  @closers %{")" => "(", "]" => "[", "}" => "{"}

  @kinds %{"spec" => :spec, "callback" => :callback, "macrocallback" => :macrocallback}
  @prefix ~r/\A@(spec|callback|macrocallback)\s+/

  @doc """
  Parses one spec's source text.

  Accepts it with or without a leading `@spec`, `@callback` or
  `@macrocallback`, across however many lines it was written on, and drops
  any `when` guard.

      iex> {:ok, spec} = Llm.Specs.parse("@spec size(t()) :: non_neg_integer()")
      iex> {spec.kind, spec.arity}
      {:spec, 1}

      iex> {:ok, spec} = Llm.Specs.parse("@callback handle(name :: String.t()) :: :ok")
      iex> {spec.kind, spec.args}
      {:callback, ["String.t()"]}

      iex> Llm.Specs.parse("@spec not a spec at all")
      :error
  """
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse(text) when is_binary(text) do
    {kind, body} = strip_prefix(text)

    with {:ok, head, return} <- split_on_arrow(body),
         {:ok, name, args} <- split_head(head) do
      {:ok,
       %{kind: kind, name: name, arity: length(args), args: args, return: drop_guard(return)}}
    end
  end

  def parse(_text), do: :error

  @doc """
  Parses every spec in a block of text.

  `Llm.SourceAnalysis` joins the clauses of a multi-clause spec with
  newlines on `symbol.spec`, so this is what that field needs. Anything
  that does not parse is dropped rather than raising.

      iex> "@spec a() :: :ok\\n@spec a(t()) :: :ok" |> Llm.Specs.parse_all() |> Enum.map(& &1.arity)
      [0, 1]
  """
  @spec parse_all(String.t() | nil) :: [t()]
  def parse_all(text) when is_binary(text) do
    text
    |> split_specs()
    |> Enum.flat_map(fn one ->
      case parse(one) do
        {:ok, spec} -> [spec]
        :error -> []
      end
    end)
  end

  def parse_all(_text), do: []

  # ---------------------------------------------------------------------------
  # Splitting
  # ---------------------------------------------------------------------------

  # A spec can wrap over several lines, so a block is split on the attribute
  # rather than on newlines. The split is a zero-width lookahead so each piece
  # keeps its own `@spec` or `@callback` and parse/1 can read the kind.
  defp split_specs(text) do
    text
    |> String.split(~r/(?=^\s*@(?:spec|callback|macrocallback)\s)/m, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp strip_prefix(text) do
    text = String.trim(text)

    case Regex.run(@prefix, text) do
      [whole, kind] ->
        rest = binary_part(text, byte_size(whole), byte_size(text) - byte_size(whole))
        {Map.fetch!(@kinds, kind), collapse_whitespace(rest)}

      nil ->
        {:spec, collapse_whitespace(text)}
    end
  end

  # Multi-line specs keep their indentation; one space reads the same and
  # compares the same.
  defp collapse_whitespace(text) do
    text |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  defp split_on_arrow(text) do
    case split_at_depth(text, "::") do
      {head, return} ->
        head = String.trim(head)
        return = String.trim(return)

        if head == "" or return == "", do: :error, else: {:ok, head, return}

      nil ->
        :error
    end
  end

  # `@spec f(a) :: b when a: var` -- the guard is not part of the return type.
  defp drop_guard(return) do
    case split_at_depth(return, " when ") do
      {before, _guard} -> String.trim(before)
      nil -> return
    end
  end

  defp split_head(head) do
    case Regex.run(~r/\A([a-zA-Z_][a-zA-Z0-9_]*[?!]?)\s*(\((.*)\))?\z/s, head) do
      [_whole, name] -> {:ok, name, []}
      [_whole, name, _parens, ""] -> {:ok, name, []}
      [_whole, name, _parens, args] -> {:ok, name, split_args(args)}
      nil -> :error
    end
  end

  defp split_args(args) do
    args
    |> split_all_at_depth(",")
    |> Enum.map(&(&1 |> String.trim() |> drop_arg_name()))
    |> Enum.reject(&(&1 == ""))
  end

  # Callbacks name their arguments: `name :: String.t()`. The type is what
  # gets indexed. A bitstring's own `::` sits inside `<<>>`, so the
  # depth-aware split leaves `<<_::8>>` alone.
  defp drop_arg_name(arg) do
    case split_at_depth(arg, "::") do
      {_name, type} -> String.trim(type)
      nil -> arg
    end
  end

  # ---------------------------------------------------------------------------
  # Depth-aware scanning
  # ---------------------------------------------------------------------------

  @doc false
  @spec split_at_depth(String.t(), String.t()) :: {String.t(), String.t()} | nil
  def split_at_depth(text, separator) do
    case find_at_depth(text, separator) do
      nil ->
        nil

      index ->
        {binary_part(text, 0, index),
         binary_part(
           text,
           index + byte_size(separator),
           byte_size(text) - index - byte_size(separator)
         )}
    end
  end

  defp split_all_at_depth(text, separator) do
    case split_at_depth(text, separator) do
      nil -> [text]
      {before, rest} -> [before | split_all_at_depth(rest, separator)]
    end
  end

  defp find_at_depth(text, separator) do
    scan(text, separator, 0, [], 0, false)
  end

  # Walks one byte at a time tracking bracket depth and whether we are inside
  # a quoted string, and reports the first separator sitting at depth zero.
  defp scan(text, separator, index, stack, bits, in_string?) do
    cond do
      index >= byte_size(text) ->
        nil

      true ->
        rest = binary_part(text, index, byte_size(text) - index)
        char = binary_part(text, index, 1)

        cond do
          in_string? and char == "\\" ->
            scan(text, separator, index + 2, stack, bits, true)

          char == "\"" ->
            scan(text, separator, index + 1, stack, bits, not in_string?)

          in_string? ->
            scan(text, separator, index + 1, stack, bits, true)

          String.starts_with?(rest, "<<") ->
            scan(text, separator, index + 2, stack, bits + 1, false)

          String.starts_with?(rest, ">>") and bits > 0 ->
            scan(text, separator, index + 2, stack, bits - 1, false)

          Map.has_key?(@openers, char) ->
            scan(text, separator, index + 1, [char | stack], bits, false)

          Map.has_key?(@closers, char) ->
            scan(text, separator, index + 1, pop(stack, Map.fetch!(@closers, char)), bits, false)

          stack == [] and bits == 0 and String.starts_with?(rest, separator) ->
            index

          true ->
            scan(text, separator, index + 1, stack, bits, false)
        end
    end
  end

  defp pop([opener | rest], opener), do: rest
  defp pop(stack, _opener), do: stack
end
