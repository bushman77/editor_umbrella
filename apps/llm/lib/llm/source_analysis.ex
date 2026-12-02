defmodule Llm.SourceAnalysis do
  @moduledoc """
  Static analysis of Elixir source: the modules a file defines, their
  functions (name, arity, clauses, guards, defaults, specs, docs, line
  ranges), and the references between modules.

  Source is only parsed, never evaluated. Module names are resolved the way
  the compiler resolves them lexically, from the AST alone:

    * static aliases (`Core.Universe.Stations`), including the `Elixir.` prefix
    * `__MODULE__` and `__MODULE__.Child` inside a `defmodule`
    * nested modules (`defmodule Inner` inside `Outer` is `Outer.Inner`, and
      `Inner` becomes an alias for it in `Outer`)
    * grouped aliases (`alias Core.{World, Universe}`)
    * names expanded through `alias` (and `alias ..., as:`) in scope
    * `alias`, `use`, `import`, `require`, `@behaviour` and `defdelegate ... to:`

  A name that cannot be known without running the code (a variable or
  `unquote` in an alias or a function name, `__MODULE__` outside a module or
  inside a `quote`, where it means the caller) is left out and reported as a
  diagnostic rather than guessed. A module that `use`s another may have
  functions injected that the source does not show; its `:completeness`
  says so. Unparseable source and unexpected failures are reported as
  diagnostics too, so `analyze/1` never raises.

  Parsing creates no new atoms: identifiers that are not already atoms stay
  strings (`static_atoms_encoder`), so analysing any number of projects
  cannot fill the atom table. Every name in the result is a string.
  """

  require Logger

  @max_diagnostics 50
  # Bump when the shape or meaning of the result changes, so stored
  # analyses (the project index) know to re-analyse.
  @analyzer_version 2

  @def_kinds [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp]
  @public_kinds ["def", "defmacro", "defguard", "defdelegate", "callback", "macrocallback"]
  @doc_attributes [:doc, :spec, :impl, :deprecated, :dialyzer]
  @type_attributes [:type, :typep, :opaque]
  @callback_attributes [:callback, :macrocallback]

  @type diagnostic :: %{
          kind: :parse_error | :unresolved_module | :dynamic_definition | :analysis_failed,
          line: pos_integer() | nil,
          message: String.t()
        }

  @type remote_call :: %{module: String.t(), function: String.t()}

  @type module_info :: %{
          name: String.t(),
          kind: String.t(),
          parent: String.t() | nil,
          line: pos_integer() | nil,
          end_line: pos_integer() | nil,
          moduledoc: String.t() | false | nil,
          behaviours: [String.t()],
          uses: [String.t()],
          struct_fields: [String.t()] | nil,
          types: [%{name: String.t(), arity: non_neg_integer(), visibility: String.t()}],
          completeness: String.t()
        }

  @type clause :: %{line: pos_integer() | nil, head: String.t() | nil, guard: boolean()}

  @type symbol :: %{
          module: String.t(),
          name: String.t(),
          arity: non_neg_integer(),
          arities: [non_neg_integer()],
          kind: String.t(),
          visibility: String.t(),
          clauses: [clause()],
          spec: String.t() | nil,
          doc: String.t() | false | nil,
          impl: String.t() | boolean() | nil,
          delegate_to: String.t() | nil,
          start_line: pos_integer() | nil,
          def_line: pos_integer() | nil,
          end_line: pos_integer() | nil
        }

  @type source_reference :: %{
          from_module: String.t() | nil,
          from_function: String.t() | nil,
          to_module: String.t(),
          to_function: String.t() | nil,
          to_arity: non_neg_integer() | nil,
          kind: String.t(),
          line: pos_integer() | nil
        }

  @type t :: %{
          defined_modules: [String.t()],
          referenced_modules: [String.t()],
          public_functions: [String.t()],
          remote_calls: [remote_call()],
          modules: [module_info()],
          symbols: [symbol()],
          references: [source_reference()],
          diagnostics: [diagnostic()]
        }

  @typedoc "Lexical scope while walking."
  @type scope :: %{
          module: String.t() | nil,
          aliases: %{String.t() => String.t()},
          quoted?: boolean(),
          function: String.t() | nil
        }

  @typedoc "A resolved name, a reason it cannot be resolved, or not a module alias at all."
  @type resolution :: {:ok, String.t()} | {:unresolved, String.t()} | :ignore

  # -- public API -------------------------------------------------------------

  @doc "Version of the analysis rules; stored analyses older than this are stale."
  @spec analyzer_version() :: pos_integer()
  def analyzer_version, do: @analyzer_version

  @doc "Analyses Elixir source text. Never raises."
  @spec analyze(String.t()) :: t()
  def analyze(content) when is_binary(content) do
    case parse(content) do
      {:ok, ast} -> analyze_ast(ast, content)
      {:error, diagnostic} -> empty([diagnostic])
    end
  rescue
    exception -> failed(exception, __STACKTRACE__)
  end

  @doc """
  Parses without evaluating and without creating atoms. Returns the AST or a
  `:parse_error` diagnostic.
  """
  @spec parse(String.t()) :: {:ok, Macro.t()} | {:error, diagnostic()}
  def parse(content) when is_binary(content) do
    case Code.string_to_quoted(content,
           columns: false,
           emit_warnings: false,
           token_metadata: true,
           static_atoms_encoder: &encode_atom/2
         ) do
      {:ok, ast} -> {:ok, ast}
      {:error, {meta, message, token}} -> {:error, parse_error(meta, message, token)}
    end
  end

  @doc """
  Analyses an already parsed AST. `content`, when given, supplies the source
  lines for clause heads and specs. Never raises.
  """
  @spec analyze_ast(Macro.t(), String.t() | nil) :: t()
  def analyze_ast(ast, content \\ nil) do
    lines = if is_binary(content), do: content |> String.split("\n") |> List.to_tuple()
    {_scope, acc} = walk(ast, new_scope(), new_acc(lines))
    finalize(acc)
  rescue
    exception -> failed(exception, __STACKTRACE__)
  end

  @doc """
  Resolves one module reference AST in `scope`. Pure: aliases a reference
  through the scope's alias table and `__MODULE__` through its module.
  """
  @spec module_name(Macro.t(), scope()) :: resolution()
  def module_name({:__aliases__, _meta, [head | rest] = parts}, scope) do
    cond do
      not Enum.all?(rest, &name?/1) ->
        {:unresolved, "dynamic module name #{safe_to_string({:__aliases__, [], parts})}"}

      head == :"Elixir" ->
        join(rest)

      name?(head) ->
        expand_alias([head | rest], scope)

      match?({:__MODULE__, _, ctx} when is_atom(ctx), head) ->
        current_module(scope, rest)

      true ->
        {:unresolved, "dynamic module name #{safe_to_string({:__aliases__, [], parts})}"}
    end
  end

  def module_name({:__MODULE__, _meta, ctx}, scope) when is_atom(ctx),
    do: current_module(scope, [])

  def module_name(atom, _scope) when is_atom(atom) and not is_nil(atom) and not is_boolean(atom),
    do: elixir_module_name(Atom.to_string(atom))

  # An atom literal the encoder kept as a string, such as :"Elixir.Foo".
  def module_name(name, _scope) when is_binary(name), do: elixir_module_name(name)

  def module_name(ast, _scope) when is_tuple(ast),
    do: {:unresolved, "dynamic module reference #{safe_to_string(ast)}"}

  def module_name(_other, _scope), do: :ignore

  @doc "An empty scope at the top of a file."
  @spec new_scope() :: scope()
  def new_scope, do: %{module: nil, aliases: %{}, quoted?: false, function: nil}

  # -- parsing helpers --------------------------------------------------------

  # Existing atoms (def, alias, :ok, Kernel names) stay atoms so the walker
  # can match them; any other identifier or atom literal stays a string.
  defp encode_atom(token, _meta) do
    {:ok, String.to_existing_atom(token)}
  rescue
    ArgumentError -> {:ok, token}
  end

  defp name?(name) when is_binary(name), do: true
  defp name?(name) when is_atom(name), do: not is_nil(name) and not is_boolean(name)
  defp name?(_other), do: false

  defp name_string(name) when is_atom(name), do: Atom.to_string(name)
  defp name_string(name) when is_binary(name), do: name

  defp elixir_module_name("Elixir." <> name), do: {:ok, name}
  defp elixir_module_name(_erlang_module), do: :ignore

  # -- resolution helpers -----------------------------------------------------

  defp expand_alias([head | rest], scope) do
    case Map.fetch(scope.aliases, name_string(head)) do
      {:ok, target} -> {:ok, Enum.join([target | Enum.map(rest, &name_string/1)], ".")}
      :error -> join([head | rest])
    end
  end

  defp current_module(%{quoted?: true}, _rest),
    do: {:unresolved, "__MODULE__ inside quote refers to the caller's module"}

  defp current_module(%{module: nil}, _rest),
    do: {:unresolved, "__MODULE__ outside any module"}

  defp current_module(%{module: module}, rest),
    do: {:ok, Enum.join([module | Enum.map(rest, &name_string/1)], ".")}

  defp join([]), do: :ignore
  defp join(parts), do: {:ok, Enum.map_join(parts, ".", &name_string/1)}

  # A bare single-segment name that no alias expands (`Enum`, `Repo`) is too
  # ambiguous to count as a project reference; only names with a dot, or
  # expanded through an alias or `__MODULE__`, are kept.
  defp reference_name({:__aliases__, _meta, [head]} = ast, scope) do
    if name?(head) and Map.has_key?(scope.aliases, name_string(head)),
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

  defp walk({kind, meta, [name_ast, body]} = node, scope, acc)
       when kind in [:defmodule, :defprotocol] and is_list(body) do
    {module, outer_scope, acc} = define_module(name_ast, meta, scope, acc)
    module_kind = if kind == :defprotocol, do: "protocol", else: "module"
    acc = open_module(acc, module, module_kind, meta, node, scope)
    inner_scope = %{scope | module: module, aliases: outer_scope.aliases, function: nil}
    {acc, saved} = start_pending(acc)
    {_inner, acc} = walk_body(body, inner_scope, acc)
    {outer_scope, restore_pending(acc, saved)}
  end

  defp walk({:defimpl, meta, [protocol_ast | rest]} = node, scope, acc) do
    opts = rest |> Enum.filter(&is_list/1) |> Enum.concat()
    {name, acc} = impl_name(protocol_ast, kw_get(opts, :for), meta, scope, acc)
    acc = if name, do: prepend(acc, :defined_modules, name), else: acc
    acc = open_module(acc, name, "impl", meta, node, scope)
    inner_scope = %{scope | module: name, function: nil}
    {acc, saved} = start_pending(acc)
    {_inner, acc} = walk_body(Enum.reject(opts, &match?({:for, _}, &1)), inner_scope, acc)
    {scope, restore_pending(acc, saved)}
  end

  defp walk({:alias, meta, [target | opts]}, scope, acc) do
    add_aliases(target, keyword(opts), meta, scope, acc, true, "alias")
  end

  defp walk({:require, meta, [target | opts]}, scope, acc) do
    opts = keyword(opts)
    add_aliases(target, opts, meta, scope, acc, kw_get(opts, :as) != nil, "require")
  end

  defp walk({directive, meta, [target | opts]}, scope, acc) when directive in [:use, :import] do
    {scope, acc} = add_aliases(target, [], meta, scope, acc, false, Atom.to_string(directive))

    acc =
      if directive == :use do
        case module_name(target, scope) do
          {:ok, used} -> update_module(acc, scope, &mark_use(&1, used))
          _not_static -> acc
        end
      else
        acc
      end

    {scope, walk_list(opts, scope, acc)}
  end

  defp walk({:defdelegate, meta, [head, opts]} = node, scope, acc) when is_list(opts) do
    {target, acc} =
      case kw_get(opts, :to) do
        nil ->
          {nil, acc}

        to_ast ->
          case module_name(to_ast, scope) do
            {:ok, name} -> {name, prepend(acc, :referenced_modules, name)}
            {:unresolved, reason} -> {nil, diagnose(acc, meta, reason)}
            :ignore -> {nil, acc}
          end
      end

    {scope, record_clause(acc, "defdelegate", meta, head, node, scope, target, kw_get(opts, :as))}
  end

  defp walk({kind, meta, [head | body]} = node, scope, acc) when kind in @def_kinds do
    acc = record_clause(acc, Atom.to_string(kind), meta, head, node, scope, nil, nil)
    function = function_label(head)
    # Only the head's arguments are walked: `def alias(x)` is a function
    # named alias, not an alias directive.
    {scope, walk_list([head_args(head) | body], %{scope | function: function}, acc)}
  end

  defp walk({:@, meta, [{attribute, _attr_meta, args}]} = node, scope, acc)
       when is_atom(attribute) and is_list(args) do
    {scope, attribute(attribute, args, meta, node, scope, acc)}
  end

  defp walk({:defstruct, _meta, [fields]}, scope, acc) do
    names = fields |> List.wrap() |> Enum.flat_map(&struct_field/1)
    acc = update_module(acc, scope, &Map.put(&1, :struct_fields, names))
    {scope, walk_discard(fields, scope, acc)}
  end

  defp walk({:quote, _meta, args}, scope, acc) when is_list(args) do
    {scope, walk_list(args, %{scope | quoted?: true}, acc)}
  end

  defp walk({unquote_kind, _meta, args}, %{quoted?: true} = scope, acc)
       when unquote_kind in [:unquote, :unquote_splicing] and is_list(args) do
    {scope, walk_list(args, %{scope | quoted?: false}, acc)}
  end

  defp walk({:|>, _meta, [left, right]}, scope, acc) do
    acc = walk_discard(left, scope, acc)
    {scope, walk_call(right, scope, acc, 1)}
  end

  # `&Mod.fun/2` and `&fun/2`.
  defp walk({:&, meta, [{:/, _, [target, arity]}]} = node, scope, acc) when is_integer(arity) do
    case target do
      {{:., _, [module_ast, function]}, _, []} when is_atom(function) or is_binary(function) ->
        {scope, remote_call(module_ast, function, arity, meta, scope, acc, "capture")}

      {name, _, ctx} when is_atom(ctx) ->
        if name?(name),
          do: {scope, local_call(acc, scope, name, arity, meta)},
          else: {scope, walk_generic(node, scope, acc)}

      _other ->
        {scope, walk_generic(node, scope, acc)}
    end
  end

  # `%Mod{...}` and `%__MODULE__{...}`.
  defp walk({:%, meta, [struct_ast, fields]}, scope, acc) do
    acc =
      case module_name(struct_ast, scope) do
        {:ok, name} ->
          acc
          |> prepend(:referenced_modules, name)
          |> add_reference(scope, name, nil, nil, "struct", meta)

        {:unresolved, reason} ->
          if match?({:__aliases__, _, _}, struct_ast) or match?({:__MODULE__, _, _}, struct_ast),
            do: diagnose(acc, meta, reason),
            else: walk_discard(struct_ast, scope, acc)

        :ignore ->
          acc
      end

    {scope, walk_discard(fields, scope, acc)}
  end

  defp walk({:__aliases__, meta, _parts} = ast, scope, acc) do
    acc =
      case reference_name(ast, scope) do
        {:ok, name} ->
          acc
          |> prepend(:referenced_modules, name)
          |> add_reference(scope, name, nil, nil, "module_ref", meta)

        {:unresolved, reason} ->
          diagnose(acc, meta, reason)

        :ignore ->
          acc
      end

    {scope, acc}
  end

  defp walk({:__MODULE__, _meta, ctx}, scope, acc) when is_atom(ctx), do: {scope, acc}

  defp walk({{:., _, _}, _, args} = call, scope, acc) when is_list(args) do
    {scope, walk_call(call, scope, acc, 0)}
  end

  defp walk({name, _meta, args} = call, scope, acc) when is_list(args) do
    if name?(name),
      do: {scope, walk_call(call, scope, acc, 0)},
      else: {scope, walk_generic(call, scope, acc)}
  end

  defp walk({_form, _meta, _args} = node, scope, acc), do: {scope, walk_generic(node, scope, acc)}

  defp walk({left, right}, scope, acc) do
    {scope, acc |> then(&walk_discard(left, scope, &1)) |> then(&walk_discard(right, scope, &1))}
  end

  defp walk(list, scope, acc) when is_list(list), do: {scope, walk_list(list, scope, acc)}

  defp walk(_literal, scope, acc), do: {scope, acc}

  # A call, possibly the right side of a pipe (`extra` = 1 for the piped
  # first argument).
  defp walk_call({{:., meta, [module_ast, function]}, _call_meta, args}, scope, acc, extra)
       when is_list(args) and (is_atom(function) or is_binary(function)) do
    acc =
      case module_ast do
        {:__aliases__, _, _} ->
          remote_call(module_ast, function, length(args) + extra, meta, scope, acc, "call")

        {:__MODULE__, _, ctx} when is_atom(ctx) ->
          remote_call(module_ast, function, length(args) + extra, meta, scope, acc, "call")

        _other ->
          walk_discard(module_ast, scope, acc)
      end

    walk_list(args, scope, acc)
  end

  defp walk_call({name, meta, args}, scope, acc, extra) when is_list(args) do
    if name?(name) do
      acc = local_call(acc, scope, name, length(args) + extra, meta)
      walk_list(args, scope, acc)
    else
      walk_generic({name, meta, args}, scope, acc)
    end
  end

  defp walk_call(other, scope, acc, _extra), do: walk_discard(other, scope, acc)

  defp walk_generic({form, _meta, args}, scope, acc) do
    acc = if is_atom(form) or is_binary(form), do: acc, else: walk_discard(form, scope, acc)
    if is_list(args), do: walk_list(args, scope, acc), else: acc
  end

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

  # -- modules ----------------------------------------------------------------

  # Resolves a `defmodule` name. Inside another module a plain alias nests
  # (`Inner` -> `Outer.Inner`) and becomes an alias in the outer module,
  # unless its first segment is already an alias, which expands instead.
  defp define_module({:__aliases__, _, [head | rest]} = name_ast, meta, scope, acc)
       when head != :"Elixir" do
    nested? =
      name?(head) and scope.module != nil and
        not Map.has_key?(scope.aliases, name_string(head))

    if nested? and Enum.all?(rest, &name?/1) do
      full = Enum.map_join([scope.module, head | rest], ".", &to_string/1)
      first = "#{scope.module}.#{head}"
      outer = put_in(scope.aliases[name_string(head)], first)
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

  # `defimpl Proto, for: Type` is the module `Proto.Type`; without `for:`
  # inside a module, the type is that module.
  defp impl_name(protocol_ast, for_ast, meta, scope, acc) do
    protocol = module_name(protocol_ast, scope)

    type =
      case for_ast do
        nil when is_binary(scope.module) -> {:ok, scope.module}
        nil -> {:unresolved, "defimpl without for: outside a module"}
        ast -> module_name(ast, scope)
      end

    case {protocol, type} do
      {{:ok, protocol}, {:ok, type}} ->
        {"#{protocol}.#{type}", prepend(acc, :referenced_modules, protocol)}

      {{:ok, protocol}, _type} ->
        {nil, diagnose(acc, meta, "defimpl #{protocol}: implementation type is not static")}

      _not_static ->
        {nil,
         diagnose(acc, meta, "defimpl #{safe_to_string(protocol_ast)}: protocol is not static")}
    end
  end

  defp open_module(acc, nil, _kind, _meta, _node, _scope), do: acc

  defp open_module(acc, name, kind, meta, node, scope) do
    if Map.has_key?(acc.modules, name) do
      acc
    else
      info = %{
        name: name,
        kind: kind,
        parent: scope.module,
        line: line(meta),
        end_line: end_line(meta, node),
        moduledoc: nil,
        behaviours: [],
        uses: [],
        struct_fields: nil,
        types: [],
        completeness: "complete"
      }

      %{acc | modules: Map.put(acc.modules, name, info), module_order: [name | acc.module_order]}
    end
  end

  defp update_module(acc, %{module: module}, fun) when is_binary(module) do
    case acc.modules do
      %{^module => info} -> %{acc | modules: Map.put(acc.modules, module, fun.(info))}
      _ -> acc
    end
  end

  defp update_module(acc, _scope, _fun), do: acc

  defp mark_use(info, used) do
    %{
      info
      | uses: info.uses ++ [used],
        completeness: incomplete(info.completeness, "use_injected")
    }
  end

  # "dynamic" (names we could not read) outranks "use_injected".
  defp incomplete("dynamic", _new), do: "dynamic"
  defp incomplete(_old, new), do: new

  defp struct_field({name, _default}), do: if(name?(name), do: [name_string(name)], else: [])
  defp struct_field(name), do: if(name?(name), do: [name_string(name)], else: [])

  # -- attributes ---------------------------------------------------------------

  defp attribute(:moduledoc, [value], _meta, _node, scope, acc) do
    update_module(acc, scope, &Map.put(&1, :moduledoc, doc_value(value)))
  end

  defp attribute(:doc, [value], meta, _node, %{module: module}, acc) when is_binary(module) do
    acc |> put_pending(:doc, doc_value(value)) |> pending_start(meta)
  end

  defp attribute(:impl, [value], meta, _node, %{module: module} = scope, acc)
       when is_binary(module) do
    impl =
      case value do
        flag when is_boolean(flag) ->
          flag

        ast ->
          case module_name(ast, scope) do
            {:ok, name} -> name
            _other -> true
          end
      end

    acc |> put_pending(:impl, impl) |> pending_start(meta)
  end

  defp attribute(:spec, [spec], meta, node, %{module: module}, acc) when is_binary(module) do
    acc = pending_start(acc, meta)

    case spec_name_arity(spec) do
      {name, arity} ->
        entry = %{module: module, name: name, arity: arity, text: source_text(acc, meta, node)}
        Map.update!(acc, :specs, &[entry | &1])

      nil ->
        acc
    end
  end

  defp attribute(kind, [spec], meta, node, %{module: module}, acc)
       when kind in @callback_attributes and is_binary(module) do
    case spec_name_arity(spec) do
      {name, arity} ->
        entry = %{
          module: module,
          name: name,
          arity: arity,
          kind: Atom.to_string(kind),
          text: source_text(acc, meta, node),
          line: line(meta),
          end_line: end_line(meta, node)
        }

        Map.update!(acc, :callbacks, &[entry | &1])

      nil ->
        acc
    end
  end

  defp attribute(kind, [type], _meta, _node, scope, acc) when kind in @type_attributes do
    case spec_name_arity(type) do
      {name, arity} ->
        entry = %{name: name, arity: arity, visibility: Atom.to_string(kind)}
        update_module(acc, scope, &Map.update!(&1, :types, fn types -> types ++ [entry] end))

      nil ->
        acc
    end
  end

  defp attribute(:behaviour, [target], meta, _node, scope, acc) do
    case module_name(target, scope) do
      {:ok, name} ->
        acc
        |> prepend(:referenced_modules, name)
        |> add_reference(scope, name, nil, nil, "behaviour", meta)
        |> update_module(scope, &Map.update!(&1, :behaviours, fn list -> list ++ [name] end))

      {:unresolved, reason} ->
        diagnose(acc, meta, reason)

      :ignore ->
        acc
    end
  end

  defp attribute(kind, args, meta, _node, scope, acc) when kind in @doc_attributes do
    acc |> pending_start(meta) |> then(&walk_list(args, scope, &1))
  end

  defp attribute(_other, args, _meta, _node, scope, acc), do: walk_list(args, scope, acc)

  defp doc_value(value) when is_binary(value), do: value
  defp doc_value(false), do: false
  defp doc_value({:<<>>, _, [value]}) when is_binary(value), do: value

  defp doc_value({sigil, _, [{:<<>>, _, [value]}, _modifiers]}) when is_binary(value) do
    if is_atom(sigil) and String.starts_with?(Atom.to_string(sigil), "sigil_"), do: value
  end

  defp doc_value(_other), do: nil

  # `name(args) :: ret`, `name(args) :: ret when ...`, `name :: ret`.
  defp spec_name_arity({:when, _, [spec | _]}), do: spec_name_arity(spec)
  defp spec_name_arity({:"::", _, [head, _result]}), do: spec_name_arity(head)

  defp spec_name_arity({name, _, args}) when is_list(args) or is_atom(args) do
    if name?(name), do: {name_string(name), length(List.wrap(args))}
  end

  defp spec_name_arity(_other), do: nil

  # Pending attributes (@doc, @impl, the first doc-like attribute's line)
  # belong to the next definition in the same module.
  defp start_pending(acc) do
    {%{acc | pending: empty_pending()}, acc.pending}
  end

  defp restore_pending(acc, saved), do: %{acc | pending: saved}

  defp empty_pending, do: %{doc: nil, impl: nil, start: nil}

  defp put_pending(acc, key, value), do: put_in(acc.pending[key], value)

  defp pending_start(%{pending: %{start: nil}} = acc, meta),
    do: put_in(acc.pending.start, line(meta))

  defp pending_start(acc, _meta), do: acc

  # -- definitions --------------------------------------------------------------

  defp record_clause(acc, kind, meta, head, node, scope, delegate_module, delegate_as) do
    cond do
      scope.quoted? or scope.module == nil ->
        acc

      true ->
        case head_call(head) do
          {:ok, name, args, guard?} ->
            name = name_string(name)
            defaults = Enum.count(args, &match?({:\\, _, _}, &1))
            line = line(meta)

            clause = %{
              module: scope.module,
              name: name,
              arity: length(args),
              defaults: defaults,
              kind: kind,
              line: line,
              end_line: end_line(meta, node),
              head: line_text(acc, line),
              guard: guard?,
              head_only?: head_only?(kind, node),
              doc: acc.pending.doc,
              impl: acc.pending.impl,
              start: acc.pending.start || line,
              delegate_to: delegate_target(delegate_module, delegate_as, name)
            }

            acc = %{acc | clauses: [clause | acc.clauses], pending: empty_pending()}

            if delegate_module do
              add_reference(
                acc,
                %{scope | function: "#{name}/#{length(args)}"},
                delegate_module,
                delegate_function(delegate_as, name),
                length(args),
                "delegate",
                meta
              )
            else
              acc
            end

          :dynamic ->
            acc
            |> Map.put(:pending, empty_pending())
            |> diagnose_kind(
              :dynamic_definition,
              meta,
              "#{kind} with a name computed at compile time: #{safe_to_string(head)}"
            )
            |> update_module(scope, &Map.put(&1, :completeness, "dynamic"))
        end
    end
  end

  defp head_call({:when, _, [head | _guards]}) do
    case head_call(head) do
      {:ok, name, args, _guard?} -> {:ok, name, args, true}
      other -> other
    end
  end

  defp head_call({name, _, args}) when is_list(args) or is_atom(args) do
    if name?(name),
      do: {:ok, name, List.wrap(if(is_list(args), do: args, else: [])), false},
      else: :dynamic
  end

  defp head_call(_head), do: :dynamic

  # `def f(a, b \\ 1)` with no body declares defaults for the clauses below.
  defp head_only?(kind, _node) when kind in ["defdelegate", "defguard", "defguardp"], do: false
  defp head_only?(_kind, {_def, _meta, [_head]}), do: true
  defp head_only?(_kind, _node), do: false

  defp delegate_target(nil, _as, _name), do: nil
  defp delegate_target(module, as, name), do: "#{module}.#{delegate_function(as, name)}"

  defp delegate_function(nil, name), do: name
  defp delegate_function(as, name), do: if(name?(as), do: name_string(as), else: name)

  defp function_label(head) do
    case head_call(head) do
      {:ok, name, args, _guard?} -> "#{name_string(name)}/#{length(args)}"
      :dynamic -> nil
    end
  end

  defp head_args({:when, _, [head | guards]}), do: [head_args(head) | guards]
  defp head_args({_name, _, args}) when is_list(args), do: args
  defp head_args(_head), do: []

  # -- references ---------------------------------------------------------------

  # `alias`/`require`/`use`/`import` targets, single or grouped
  # (`Base.{A, B}`). Each resolved target is a referenced module; with
  # `register?` it also becomes an alias (its last segment, or `as:`).
  defp add_aliases({{:., _, [base, :{}]}, _, children}, _opts, meta, scope, acc, register?, kind)
       when is_list(children) do
    case module_name(base, scope) do
      {:ok, base_name} ->
        Enum.reduce(children, {scope, acc}, fn child, {scope, acc} ->
          case child_name(child, base_name) do
            {:ok, name} -> register(name, nil, meta, scope, acc, register?, kind)
            {:unresolved, reason} -> {scope, diagnose(acc, meta, reason)}
          end
        end)

      {:unresolved, reason} ->
        {scope, diagnose(acc, meta, "grouped alias #{safe_to_string(base)}.{...}: #{reason}")}

      :ignore ->
        {scope, acc}
    end
  end

  defp add_aliases(target, opts, meta, scope, acc, register?, kind) do
    case module_name(target, scope) do
      {:ok, name} -> register(name, kw_get(opts, :as), meta, scope, acc, register?, kind)
      {:unresolved, reason} -> {scope, diagnose(acc, meta, reason)}
      :ignore -> {scope, acc}
    end
  end

  defp child_name({:__aliases__, _, parts}, base_name) when is_list(parts) do
    if Enum.all?(parts, &name?/1),
      do: {:ok, Enum.map_join([base_name | parts], ".", &name_string/1)},
      else: {:unresolved, "dynamic module name in group #{base_name}.{...}"}
  end

  defp child_name(other, base_name),
    do: {:unresolved, "unsupported entry #{safe_to_string(other)} in group #{base_name}.{...}"}

  defp register(name, as_ast, meta, scope, acc, register?, kind) do
    acc =
      acc
      |> prepend(:referenced_modules, name)
      |> add_reference(scope, name, nil, nil, kind, meta)

    case {register?, as_ast} do
      {false, _as} ->
        {scope, acc}

      {true, {:__aliases__, _, [as]}} ->
        if name?(as),
          do: {put_in(scope.aliases[name_string(as)], name), acc},
          else: {scope, acc}

      {true, nil} ->
        short = name |> String.split(".") |> List.last()
        {put_in(scope.aliases[short], name), acc}

      {true, _other} ->
        {scope, acc}
    end
  end

  defp remote_call(module_ast, function, arity, meta, scope, acc, kind) do
    case reference_name(module_ast, scope) do
      {:ok, module} ->
        function = name_string(function)

        acc
        |> prepend(:referenced_modules, module)
        |> prepend(:remote_calls, %{module: module, function: function})
        |> add_reference(scope, module, function, arity, kind, meta)

      {:unresolved, reason} ->
        diagnose(acc, meta, "call #{safe_to_string(module_ast)}.#{function}: #{reason}")

      :ignore ->
        acc
    end
  end

  # Local calls are kept only if the module defines that name and arity
  # (decided in `finalize/1`); the rest are Kernel or imports.
  defp local_call(acc, %{module: module, function: function, quoted?: false}, name, arity, meta)
       when is_binary(module) and is_binary(function) do
    call = %{
      module: module,
      from: function,
      name: name_string(name),
      arity: arity,
      line: line(meta)
    }

    Map.update!(acc, :local_calls, &[call | &1])
  end

  defp local_call(acc, _scope, _name, _arity, _meta), do: acc

  defp add_reference(acc, scope, to_module, to_function, to_arity, kind, meta) do
    reference = %{
      from_module: scope.module,
      from_function: scope.function,
      to_module: to_module,
      to_function: to_function,
      to_arity: to_arity,
      kind: kind,
      line: line(meta)
    }

    Map.update!(acc, :references, &[reference | &1])
  end

  # -- finalize -------------------------------------------------------------------

  defp new_acc(lines) do
    %{
      lines: lines,
      defined_modules: [],
      referenced_modules: [],
      remote_calls: [],
      diagnostics: [],
      modules: %{},
      module_order: [],
      clauses: [],
      specs: [],
      callbacks: [],
      references: [],
      local_calls: [],
      pending: empty_pending()
    }
  end

  defp finalize(acc) do
    specs = Enum.reverse(acc.specs)
    symbols = build_symbols(Enum.reverse(acc.clauses), specs) ++ callback_symbols(acc.callbacks)

    defined =
      symbols
      |> Enum.flat_map(fn symbol ->
        Enum.map(symbol.arities, &{symbol.module, symbol.name, &1})
      end)
      |> MapSet.new()

    local_references =
      acc.local_calls
      |> Enum.reverse()
      |> Enum.filter(&MapSet.member?(defined, {&1.module, &1.name, &1.arity}))
      |> Enum.map(fn call ->
        %{
          from_module: call.module,
          from_function: call.from,
          to_module: call.module,
          to_function: call.name,
          to_arity: call.arity,
          kind: "local_call",
          line: call.line
        }
      end)

    %{
      defined_modules: acc.defined_modules |> Enum.reverse() |> Enum.uniq(),
      referenced_modules: acc.referenced_modules |> Enum.reverse() |> Enum.uniq(),
      public_functions:
        symbols
        |> Enum.filter(&(&1.kind in ["def", "defdelegate"]))
        |> Enum.map(& &1.name)
        |> Enum.uniq(),
      remote_calls: acc.remote_calls |> Enum.reverse() |> Enum.uniq(),
      modules: acc.module_order |> Enum.reverse() |> Enum.map(&Map.fetch!(acc.modules, &1)),
      symbols: symbols,
      references:
        (Enum.reverse(acc.references) ++ local_references)
        |> Enum.uniq()
        |> Enum.sort_by(&(&1.line || 0)),
      diagnostics: acc.diagnostics |> Enum.reverse() |> Enum.take(@max_diagnostics)
    }
  end

  # Clauses of the same module, name and arity are one function, in source
  # order. Defaults make it callable at lower arities too.
  defp build_symbols(clauses, specs) do
    clauses
    |> Enum.group_by(&{&1.module, &1.name, &1.arity})
    |> Enum.map(fn {{module, name, arity}, group} ->
      first = hd(group)
      defaults = group |> Enum.map(& &1.defaults) |> Enum.max()
      arities = Enum.to_list((arity - defaults)..arity//1)
      # Protocol functions and other bodiless heads still count as clauses
      # when there is nothing else.
      bodies =
        case Enum.reject(group, & &1.head_only?) do
          [] -> group
          with_bodies -> with_bodies
        end

      %{
        module: module,
        name: name,
        arity: arity,
        arities: arities,
        kind: first.kind,
        visibility: if(first.kind in @public_kinds, do: "public", else: "private"),
        clauses: Enum.map(bodies, &%{line: &1.line, head: &1.head, guard: &1.guard}),
        spec: spec_text(specs, module, name, arities),
        # `false` is a value here (`@doc false`, `@impl false`), so look
        # for the first clause where it was set at all.
        doc: first_set(group, :doc),
        impl: first_set(group, :impl),
        delegate_to: first.delegate_to,
        start_line:
          group |> Enum.map(& &1.start) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end),
        def_line: first.line,
        end_line:
          group |> Enum.map(& &1.end_line) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
      }
    end)
    |> Enum.sort_by(&{&1.def_line || 0, &1.name, &1.arity})
  end

  defp first_set(group, key) do
    case Enum.find(group, &(not is_nil(Map.fetch!(&1, key)))) do
      nil -> nil
      clause -> Map.fetch!(clause, key)
    end
  end

  defp spec_text(specs, module, name, arities) do
    specs
    |> Enum.filter(&(&1.module == module and &1.name == name and &1.arity in arities))
    |> Enum.map(& &1.text)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  defp callback_symbols(callbacks) do
    callbacks
    |> Enum.reverse()
    |> Enum.map(fn callback ->
      %{
        module: callback.module,
        name: callback.name,
        arity: callback.arity,
        arities: [callback.arity],
        kind: callback.kind,
        visibility: "public",
        clauses: [],
        spec: callback.text,
        doc: nil,
        impl: nil,
        delegate_to: nil,
        start_line: callback.line,
        def_line: callback.line,
        end_line: callback.end_line
      }
    end)
  end

  defp empty(diagnostics) do
    %{
      defined_modules: [],
      referenced_modules: [],
      public_functions: [],
      remote_calls: [],
      modules: [],
      symbols: [],
      references: [],
      diagnostics: diagnostics
    }
  end

  defp failed(exception, stacktrace) do
    Logger.warning(
      "Source analysis failed; continuing without it:\n" <>
        Exception.format(:error, exception, stacktrace)
    )

    empty([%{kind: :analysis_failed, line: nil, message: Exception.message(exception)}])
  end

  # -- small helpers ----------------------------------------------------------------

  defp prepend(acc, _key, nil), do: acc
  defp prepend(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  defp diagnose(acc, meta, message), do: diagnose_kind(acc, :unresolved_module, meta, message)

  defp diagnose_kind(acc, kind, meta, message) do
    diagnostic = %{kind: kind, line: line(meta), message: message}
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

  # The last line of a node: its `end`, the end of its expression, or the
  # largest line anywhere inside it.
  defp end_line(meta, node) do
    meta_line(meta, :end) || meta_line(meta, :end_of_expression) || max_line(node, line(meta))
  end

  defp meta_line(meta, key) do
    case Keyword.get(meta, key) do
      nested when is_list(nested) -> line(nested)
      _ -> nil
    end
  end

  defp max_line({form, meta, args}, best) when is_list(meta) do
    best =
      Enum.max([
        best || 0,
        line(meta) || 0,
        meta_line(meta, :end) || 0,
        meta_line(meta, :closing) || 0
      ])

    best = max_line(form, best)
    if is_list(args), do: Enum.reduce(args, best, &max_line/2), else: best
  end

  defp max_line({left, right}, best), do: max_line(right, max_line(left, best))
  defp max_line(list, best) when is_list(list), do: Enum.reduce(list, best, &max_line/2)
  defp max_line(_literal, best), do: best

  defp line_text(%{lines: lines}, line) when is_tuple(lines) and is_integer(line) do
    if line <= tuple_size(lines), do: lines |> elem(line - 1) |> String.trim()
  end

  defp line_text(_acc, _line), do: nil

  defp source_text(%{lines: lines}, meta, node) when is_tuple(lines) do
    first = line(meta)
    last = end_line(meta, node) || first

    if is_integer(first) and first <= tuple_size(lines) do
      first..min(last, tuple_size(lines))
      |> Enum.map_join("\n", &elem(lines, &1 - 1))
      |> String.trim()
    end
  end

  defp source_text(_acc, _meta, _node), do: nil

  # A keyword list written as the last argument (`alias X, as: Y`).
  defp keyword([list]) when is_list(list), do: if(kw_list?(list), do: list, else: [])
  defp keyword(_opts), do: []

  defp kw_list?(list), do: Enum.all?(list, &match?({_key, _value}, &1))

  defp kw_get(list, key) when is_list(list) do
    case List.keyfind(list, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp kw_get(_other, _key), do: nil

  defp safe_to_string(ast) do
    ast |> Macro.to_string() |> String.slice(0, 80)
  rescue
    _error -> inspect(ast, limit: 5, printable_limit: 80)
  end
end
