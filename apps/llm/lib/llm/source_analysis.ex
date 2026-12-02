defmodule Llm.SourceAnalysis do
  @moduledoc """
  Static analysis of Elixir source for context selection: which modules a
  file defines and references, its public functions and its remote calls.

  Source is only parsed, never evaluated. Module names are resolved the way
  the compiler resolves them lexically, from the AST alone:

    * static aliases (`Core.Universe.Stations`), including the `Elixir.` prefix
    * `__MODULE__` and `__MODULE__.Child` inside a `defmodule`
    * nested modules (`defmodule Inner` inside `Outer` is `Outer.Inner`, and
      `Inner` becomes an alias for it in `Outer`)
    * grouped aliases (`alias Core.{World, Universe}`)
    * names expanded through `alias` (and `alias ..., as:`) in scope
    * `alias`, `use`, `import`, `require` and `defdelegate ... to:`

  A name that cannot be known without running the code (a variable or
  `unquote` in an alias, `__MODULE__` outside a module or inside a `quote`,
  where it means the caller) is left out and reported as a diagnostic rather
  than guessed. Unparseable source and unexpected failures are reported the
  same way, so `analyze/1` never raises.
  """

  require Logger

  @max_diagnostics 50

  @type diagnostic :: %{
          kind: :parse_error | :unresolved_module | :analysis_failed,
          line: pos_integer() | nil,
          message: String.t()
        }

  @type remote_call :: %{module: String.t(), function: String.t()}

  @type t :: %{
          defined_modules: [String.t()],
          referenced_modules: [String.t()],
          public_functions: [atom()],
          remote_calls: [remote_call()],
          diagnostics: [diagnostic()]
        }

  @typedoc "Lexical scope while walking: enclosing module, aliases, inside a quote?"
  @type scope :: %{
          module: String.t() | nil,
          aliases: %{String.t() => String.t()},
          quoted?: boolean()
        }

  @typedoc "A resolved name, a reason it cannot be resolved, or not a module alias at all."
  @type resolution :: {:ok, String.t()} | {:unresolved, String.t()} | :ignore

  # -- public API -------------------------------------------------------------

  @doc "Analyses Elixir source text. Never raises."
  @spec analyze(String.t()) :: t()
  def analyze(content) when is_binary(content) do
    case Code.string_to_quoted(content, columns: false, emit_warnings: false) do
      {:ok, ast} ->
        analyze_ast(ast)

      {:error, {meta, message, token}} ->
        empty([parse_error(meta, message, token)])
    end
  rescue
    exception ->
      Logger.warning(
        "Source analysis failed; continuing without it:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      empty([
        %{kind: :analysis_failed, line: nil, message: Exception.message(exception)}
      ])
  end

  @doc "Analyses an already parsed AST. Never raises."
  @spec analyze_ast(Macro.t()) :: t()
  def analyze_ast(ast) do
    {_scope, acc} = walk(ast, new_scope(), new_acc())

    %{
      defined_modules: acc.defined_modules |> Enum.reverse() |> Enum.uniq(),
      referenced_modules: acc.referenced_modules |> Enum.reverse() |> Enum.uniq(),
      public_functions: acc.public_functions |> Enum.reverse() |> Enum.uniq(),
      remote_calls: acc.remote_calls |> Enum.reverse() |> Enum.uniq(),
      diagnostics: acc.diagnostics |> Enum.reverse() |> Enum.take(@max_diagnostics)
    }
  rescue
    exception ->
      Logger.warning(
        "Source analysis failed; continuing without it:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      empty([
        %{kind: :analysis_failed, line: nil, message: Exception.message(exception)}
      ])
  end

  @doc """
  Resolves one module reference AST in `scope`. Pure: aliases a reference
  through the scope's alias table and `__MODULE__` through its module.
  """
  @spec module_name(Macro.t(), scope()) :: resolution()
  def module_name({:__aliases__, _meta, [head | rest] = parts}, scope) do
    cond do
      not Enum.all?(rest, &is_atom/1) ->
        {:unresolved, "dynamic module name #{safe_to_string({:__aliases__, [], parts})}"}

      head == :"Elixir" ->
        join(rest)

      is_atom(head) ->
        expand_alias([head | rest], scope)

      match?({:__MODULE__, _, ctx} when is_atom(ctx), head) ->
        current_module(scope, rest)

      true ->
        {:unresolved, "dynamic module name #{safe_to_string({:__aliases__, [], parts})}"}
    end
  end

  def module_name({:__MODULE__, _meta, ctx}, scope) when is_atom(ctx),
    do: current_module(scope, [])

  def module_name(atom, _scope)
      when is_atom(atom) and not is_nil(atom) and not is_boolean(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> name -> {:ok, name}
      _erlang_module -> :ignore
    end
  end

  def module_name(ast, _scope) when is_tuple(ast),
    do: {:unresolved, "dynamic module reference #{safe_to_string(ast)}"}

  def module_name(_other, _scope), do: :ignore

  @doc "An empty scope at the top of a file."
  @spec new_scope() :: scope()
  def new_scope, do: %{module: nil, aliases: %{}, quoted?: false}

  # -- resolution helpers -----------------------------------------------------

  defp expand_alias([head | rest], scope) do
    case Map.fetch(scope.aliases, Atom.to_string(head)) do
      {:ok, target} -> {:ok, Enum.join([target | Enum.map(rest, &Atom.to_string/1)], ".")}
      :error -> join([head | rest])
    end
  end

  defp current_module(%{quoted?: true}, _rest),
    do: {:unresolved, "__MODULE__ inside quote refers to the caller's module"}

  defp current_module(%{module: nil}, _rest),
    do: {:unresolved, "__MODULE__ outside any module"}

  defp current_module(%{module: module}, rest),
    do: {:ok, Enum.join([module | Enum.map(rest, &Atom.to_string/1)], ".")}

  defp join([]), do: :ignore
  defp join(parts), do: {:ok, Enum.map_join(parts, ".", &Atom.to_string/1)}

  # A bare single-segment name that no alias expands (`Enum`, `Repo`) is too
  # ambiguous to count as a project reference; only names with a dot, or
  # expanded through an alias or `__MODULE__`, are kept.
  defp reference_name({:__aliases__, _meta, [head]} = ast, scope) when is_atom(head) do
    if Map.has_key?(scope.aliases, Atom.to_string(head)),
      do: module_name(ast, scope),
      else: :ignore
  end

  defp reference_name(ast, scope), do: module_name(ast, scope)

  # -- walk -------------------------------------------------------------------

  # Every clause returns `{scope_after, acc}`. Only blocks pass scope on from
  # one expression to the next; anything nested (function bodies, `if`,
  # `case`, ...) gets a copy, so its aliases do not leak out.
  defp walk({:__block__, _meta, exprs}, scope, acc) when is_list(exprs) do
    Enum.reduce(exprs, {scope, acc}, fn expr, {scope, acc} -> walk(expr, scope, acc) end)
  end

  defp walk({:defmodule, meta, [name_ast, body]}, scope, acc) do
    {module, outer_scope, acc} = define_module(name_ast, meta, scope, acc)
    inner_scope = %{scope | module: module, aliases: outer_scope.aliases}
    {_inner, acc} = walk_body(body, inner_scope, acc)
    {outer_scope, acc}
  end

  defp walk({:alias, meta, [target | opts]}, scope, acc) do
    add_aliases(target, keyword(opts), meta, scope, acc, true)
  end

  defp walk({:require, meta, [target | opts]}, scope, acc) do
    opts = keyword(opts)
    add_aliases(target, opts, meta, scope, acc, Keyword.has_key?(opts, :as))
  end

  defp walk({directive, meta, [target | opts]}, scope, acc) when directive in [:use, :import] do
    {scope, acc} = add_aliases(target, [], meta, scope, acc, false)
    {scope, walk_list(opts, scope, acc)}
  end

  defp walk({:defdelegate, meta, [head, opts]}, scope, acc) when is_list(opts) do
    acc =
      case Keyword.fetch(opts, :to) do
        {:ok, target} -> reference(target, meta, scope, acc, &module_name/2)
        :error -> acc
      end

    {scope, prepend(acc, :public_functions, def_name(head))}
  end

  defp walk({kind, _meta, [head | body]}, scope, acc)
       when kind in [:def, :defp, :defmacro, :defmacrop] do
    acc = if kind == :def, do: prepend(acc, :public_functions, def_name(head)), else: acc
    # Only the head's arguments are walked: `def alias(x)` is a function
    # named alias, not an alias directive.
    {scope, walk_list([head_args(head) | body], scope, acc)}
  end

  defp walk({:quote, _meta, args}, scope, acc) when is_list(args) do
    {scope, walk_list(args, %{scope | quoted?: true}, acc)}
  end

  defp walk({unquote_kind, _meta, args}, %{quoted?: true} = scope, acc)
       when unquote_kind in [:unquote, :unquote_splicing] and is_list(args) do
    {scope, walk_list(args, %{scope | quoted?: false}, acc)}
  end

  defp walk({:__aliases__, meta, _parts} = ast, scope, acc) do
    {scope, reference(ast, meta, scope, acc, &reference_name/2)}
  end

  defp walk({:__MODULE__, _meta, ctx}, scope, acc) when is_atom(ctx), do: {scope, acc}

  # Remote call: `Mod.fun(args)`, `__MODULE__.fun(args)`.
  defp walk({{:., meta, [module_ast, function]}, _call_meta, args}, scope, acc)
       when is_atom(function) do
    acc =
      case module_ast do
        {:__aliases__, _, _} ->
          remote_call(module_ast, function, meta, scope, acc)

        {:__MODULE__, _, ctx} when is_atom(ctx) ->
          remote_call(module_ast, function, meta, scope, acc)

        _other ->
          walk_discard(module_ast, scope, acc)
      end

    {scope, walk_list(List.wrap(args), scope, acc)}
  end

  defp walk({form, _meta, args}, scope, acc) do
    acc = if is_atom(form), do: acc, else: walk_discard(form, scope, acc)
    {scope, if(is_list(args), do: walk_list(args, scope, acc), else: acc)}
  end

  defp walk({left, right}, scope, acc) do
    {scope, acc |> then(&walk_discard(left, scope, &1)) |> then(&walk_discard(right, scope, &1))}
  end

  defp walk(list, scope, acc) when is_list(list), do: {scope, walk_list(list, scope, acc)}

  defp walk(_literal, scope, acc), do: {scope, acc}

  defp walk_list(list, scope, acc) do
    Enum.reduce(list, acc, &walk_discard(&1, scope, &2))
  end

  defp walk_discard(ast, scope, acc) do
    {_scope, acc} = walk(ast, scope, acc)
    acc
  end

  # `[do: body]` (or any keyword list) as written after `defmodule Name`.
  defp walk_body(body, scope, acc) when is_list(body) do
    Enum.reduce(body, {scope, acc}, fn
      {_key, expr}, {scope, acc} -> walk(expr, scope, acc)
      other, {scope, acc} -> walk(other, scope, acc)
    end)
  end

  defp walk_body(body, scope, acc), do: walk(body, scope, acc)

  # -- directives -------------------------------------------------------------

  # Resolves a `defmodule` name. Inside another module a plain alias nests
  # (`Inner` -> `Outer.Inner`) and becomes an alias in the outer module,
  # unless its first segment is already an alias, which expands instead.
  defp define_module({:__aliases__, _, [head | rest]} = name_ast, meta, scope, acc)
       when is_atom(head) and head != :"Elixir" do
    nested? = scope.module != nil and not Map.has_key?(scope.aliases, Atom.to_string(head))

    if nested? and Enum.all?(rest, &is_atom/1) do
      full = Enum.map_join([scope.module, head | rest], ".", &to_string/1)
      first = "#{scope.module}.#{head}"
      outer = put_in(scope.aliases[Atom.to_string(head)], first)
      {full, outer, prepend(acc, :defined_modules, full)}
    else
      resolve_defined(name_ast, meta, scope, acc)
    end
  end

  defp define_module(name_ast, meta, scope, acc), do: resolve_defined(name_ast, meta, scope, acc)

  defp resolve_defined(name_ast, meta, scope, acc) do
    case module_name(name_ast, scope) do
      {:ok, name} ->
        {name, scope, prepend(acc, :defined_modules, name)}

      {:unresolved, reason} ->
        {nil, scope, diagnose(acc, meta, "defmodule #{safe_to_string(name_ast)}: #{reason}")}

      :ignore ->
        {nil, scope, acc}
    end
  end

  # `alias`/`require`/`use`/`import` targets, single or grouped
  # (`Base.{A, B}`). Each resolved target is a referenced module; with
  # `register?` it also becomes an alias (its last segment, or `as:`).
  defp add_aliases(
         {{:., _, [base, :{}]}, _, children},
         _opts,
         meta,
         scope,
         acc,
         register?
       )
       when is_list(children) do
    case module_name(base, scope) do
      {:ok, base_name} ->
        Enum.reduce(children, {scope, acc}, fn child, {scope, acc} ->
          case child_name(child, base_name) do
            {:ok, name} -> register(name, nil, scope, acc, register?)
            {:unresolved, reason} -> {scope, diagnose(acc, meta, reason)}
          end
        end)

      {:unresolved, reason} ->
        {scope, diagnose(acc, meta, "grouped alias #{safe_to_string(base)}.{...}: #{reason}")}

      :ignore ->
        {scope, acc}
    end
  end

  defp add_aliases(target, opts, meta, scope, acc, register?) do
    case module_name(target, scope) do
      {:ok, name} ->
        register(name, Keyword.get(opts, :as), scope, acc, register?)

      {:unresolved, reason} ->
        {scope, diagnose(acc, meta, reason)}

      :ignore ->
        {scope, acc}
    end
  end

  defp child_name({:__aliases__, _, parts}, base_name) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1),
      do: {:ok, Enum.map_join([base_name | parts], ".", &to_string/1)},
      else: {:unresolved, "dynamic module name in group #{base_name}.{...}"}
  end

  defp child_name(other, base_name),
    do: {:unresolved, "unsupported entry #{safe_to_string(other)} in group #{base_name}.{...}"}

  defp register(name, as_ast, scope, acc, register?) do
    acc = prepend(acc, :referenced_modules, name)

    cond do
      not register? ->
        {scope, acc}

      match?({:__aliases__, _, [as]} when is_atom(as), as_ast) ->
        {:__aliases__, _, [as]} = as_ast
        {put_in(scope.aliases[Atom.to_string(as)], name), acc}

      as_ast == nil ->
        short = name |> String.split(".") |> List.last()
        {put_in(scope.aliases[short], name), acc}

      true ->
        {scope, acc}
    end
  end

  defp reference(ast, meta, scope, acc, resolver) do
    case resolver.(ast, scope) do
      {:ok, name} -> prepend(acc, :referenced_modules, name)
      {:unresolved, reason} -> diagnose(acc, meta, reason)
      :ignore -> acc
    end
  end

  defp remote_call(module_ast, function, meta, scope, acc) do
    case reference_name(module_ast, scope) do
      {:ok, module} ->
        acc
        |> prepend(:referenced_modules, module)
        |> prepend(:remote_calls, %{module: module, function: Atom.to_string(function)})

      {:unresolved, reason} ->
        diagnose(acc, meta, "call #{safe_to_string(module_ast)}.#{function}: #{reason}")

      :ignore ->
        acc
    end
  end

  # -- accumulator ------------------------------------------------------------

  defp new_acc do
    %{
      defined_modules: [],
      referenced_modules: [],
      public_functions: [],
      remote_calls: [],
      diagnostics: []
    }
  end

  defp empty(diagnostics) do
    %{
      defined_modules: [],
      referenced_modules: [],
      public_functions: [],
      remote_calls: [],
      diagnostics: diagnostics
    }
  end

  defp prepend(acc, _key, nil), do: acc
  defp prepend(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  defp diagnose(acc, meta, message) do
    diagnostic = %{kind: :unresolved_module, line: line(meta), message: message}
    Map.update!(acc, :diagnostics, &[diagnostic | &1])
  end

  defp parse_error(meta, message, token) do
    message =
      case message do
        {prefix, suffix} when is_binary(prefix) and is_binary(suffix) -> prefix <> suffix
        text when is_binary(text) -> text
        other -> inspect(other)
      end

    %{kind: :parse_error, line: line(meta), message: String.trim("#{message}#{token}")}
  end

  defp line(meta) when is_list(meta) do
    case Keyword.get(meta, :line) do
      line when is_integer(line) and line > 0 -> line
      _ -> nil
    end
  end

  defp line(_meta), do: nil

  defp keyword(opts) do
    case opts do
      [list] when is_list(list) -> if Keyword.keyword?(list), do: list, else: []
      _ -> []
    end
  end

  defp head_args({:when, _, [head | guards]}), do: [head_args(head) | guards]
  defp head_args({_name, _, args}) when is_list(args), do: args
  defp head_args(_head), do: []

  # `def name(args)`, `def name(args) when guard`, bodiless heads.
  defp def_name({:when, _, [head | _]}), do: def_name(head)
  defp def_name({name, _, args}) when is_atom(name) and (is_list(args) or is_atom(args)), do: name
  defp def_name(_head), do: nil

  defp safe_to_string(ast) do
    ast |> Macro.to_string() |> String.slice(0, 80)
  rescue
    _error -> inspect(ast, limit: 5, printable_limit: 80)
  end
end
