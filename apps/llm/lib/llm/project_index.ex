defmodule Llm.ProjectIndex do
  @moduledoc """
  The port to the persistent project index.

  llm has no database. The index is stored and maintained by another app
  (the editor app's `Editor.ProjectIndex`), configured at run time:

      config :llm, project_index: Editor.ProjectIndex

  This module defines the callbacks that store implements, and calls it.
  With no store configured, or when the store fails, every call returns
  `{:error, :unavailable}` or `{:error, {:store_failed, message}}`, so
  callers can say the index is unavailable instead of guessing. Results are
  plain maps; names are strings.
  """

  require Logger

  @type root :: String.t()

  @type status :: %{
          root: String.t(),
          status: String.t(),
          eligible_files: non_neg_integer(),
          indexed_files: non_neg_integer(),
          failed_files: non_neg_integer(),
          skipped_files: non_neg_integer(),
          modules: non_neg_integer(),
          symbols: non_neg_integer(),
          chunks: non_neg_integer(),
          branch: String.t() | nil,
          head_sha: String.t() | nil,
          last_indexed_at: DateTime.t() | nil,
          last_error: String.t() | nil
        }

  @type module_hit :: %{
          name: String.t(),
          kind: String.t(),
          path: String.t(),
          line: pos_integer() | nil,
          end_line: pos_integer() | nil,
          moduledoc: String.t() | nil,
          behaviours: [String.t()],
          uses: [String.t()],
          struct_fields: [String.t()] | nil,
          types: [map()],
          completeness: String.t(),
          file_status: String.t()
        }

  @type symbol_hit :: %{
          module: String.t(),
          name: String.t(),
          arity: non_neg_integer(),
          arities: [non_neg_integer()],
          kind: String.t(),
          visibility: String.t(),
          clauses: [map()],
          spec: String.t() | nil,
          doc: String.t() | nil,
          impl: String.t() | nil,
          delegate_to: String.t() | nil,
          path: String.t(),
          start_line: pos_integer() | nil,
          def_line: pos_integer() | nil,
          end_line: pos_integer() | nil
        }

  @type reference_hit :: %{
          from_module: String.t() | nil,
          from_function: String.t() | nil,
          to_module: String.t(),
          to_function: String.t() | nil,
          to_arity: non_neg_integer() | nil,
          kind: String.t(),
          path: String.t(),
          line: pos_integer() | nil
        }

  @type error :: {:error, :unavailable | :not_indexed | {:store_failed, String.t()} | term()}

  @doc "Coverage and freshness of the index for `root`."
  @callback status(root()) :: {:ok, status()} | error()

  @doc "Modules named exactly `name`."
  @callback find_module(root(), name :: String.t()) :: {:ok, [module_hit()]} | error()

  @doc """
  Functions named `name`, optionally in `module` and callable with `arity`
  (a function with defaults matches each arity it can be called with).
  """
  @callback find_symbols(
              root(),
              module :: String.t() | nil,
              name :: String.t(),
              arity :: non_neg_integer() | nil
            ) :: {:ok, [symbol_hit()]} | error()

  @doc "Every function of `module`, in source order."
  @callback list_functions(root(), module :: String.t()) :: {:ok, [symbol_hit()]} | error()

  @doc """
  Everything referring to `module`, and to `function`/`arity` when given:
  calls, captures, aliases, imports, requires, uses, behaviours, delegates
  and plain module mentions, each with the file and line it appears on.

  This is the reverse direction of `find_symbols/4` -- not "where is this
  defined" but "what depends on it" -- and it is the only way to answer
  which callers a change would affect without reading every file. Names
  that could not be resolved statically are recorded as file diagnostics
  rather than references, so a hit is a resolved reference.
  """
  @callback find_references(
              root(),
              module :: String.t(),
              function :: String.t() | nil,
              arity :: non_neg_integer() | nil
            ) :: {:ok, [reference_hit()]} | error()

  @doc "Workspace-scoped hybrid source retrieval over indexed chunks."
  @callback hybrid_search(root(), query :: String.t(), limit :: pos_integer()) ::
              {:ok, [map()]} | error()

  @optional_callbacks hybrid_search: 3

  @doc """
  Builds or rebuilds the index for `root`, in the calling process.

  Named build_index rather than index_project because the adapter already has
  an index_project/2 with a default argument, which would define a conflicting
  index_project/1.
  """
  @callback build_index(root()) :: {:ok, map()} | error()

  @doc "The configured store module, or nil."
  @spec store() :: module() | nil
  def store, do: Application.get_env(:llm, :project_index)

  @spec status(root()) :: {:ok, status()} | error()
  def status(root), do: call(:status, [root])

  @spec find_module(root(), String.t()) :: {:ok, [module_hit()]} | error()
  def find_module(root, name), do: call(:find_module, [root, name])

  @spec find_symbols(root(), String.t() | nil, String.t(), non_neg_integer() | nil) ::
          {:ok, [symbol_hit()]} | error()
  def find_symbols(root, module, name, arity \\ nil),
    do: call(:find_symbols, [root, module, name, arity])

  @spec list_functions(root(), String.t()) :: {:ok, [symbol_hit()]} | error()
  def list_functions(root, module), do: call(:list_functions, [root, module])

  @spec build_index(root()) :: {:ok, map()} | error()
  def build_index(root), do: call(:build_index, [root])

  @spec find_references(root(), String.t(), String.t() | nil, non_neg_integer() | nil) ::
          {:ok, [reference_hit()]} | error()
  def find_references(root, module, function \\ nil, arity \\ nil),
    do: call(:find_references, [root, module, function, arity])

  @spec hybrid_search(root(), String.t(), pos_integer()) :: {:ok, [map()]} | error()
  def hybrid_search(root, query, limit \\ 12), do: call(:hybrid_search, [root, query, limit])

  # A store that raises or exits must not take the caller (often the tool
  # loop) down; the failure is logged and returned.
  defp call(function, args) do
    case store() do
      nil -> {:error, :unavailable}
      module -> apply(module, function, args)
    end
  rescue
    exception ->
      Logger.error(
        "Project index #{function} failed:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      {:error, {:store_failed, Exception.message(exception)}}
  catch
    :exit, reason ->
      Logger.error("Project index #{function} exited: #{inspect(reason, limit: 20)}")
      {:error, {:store_failed, "exited: #{inspect(reason, limit: 5)}"}}
  end
end
