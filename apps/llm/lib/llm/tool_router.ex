defmodule Llm.ToolRouter do
  @moduledoc """
  Whitelisted tool definitions and tool execution for local Qwen tool calls.

  Rules:
    * Only tools listed in `tools/0` may be executed.
    * Unknown tools return structured errors.
    * No arbitrary shell execution.
    * File tools must stay inside the provided workspace root.
  """

  @type tool_name :: String.t()
  @type tool_args :: map()
  @type tool_result :: {:ok, map()} | {:error, map()}

  # Tab-separated: short hash, author date, subject. Dates let the model
  # answer "what changed today?"; --oneline had none.
  @git_log_format "--format=%h%x09%ad%x09%s"

  @default_max_read_bytes 200_000

  # Must be defined above its use: an attribute read before it is set is
  # nil, and `length(hits) <= nil` is always true under Elixir's term
  # ordering (numbers sort before atoms), so the cap silently did nothing.
  @max_source_references 40

  # One page of git text output. Page.encode may page it smaller still.
  @git_page_max_bytes 20_000

  # mix_run is an allowlist, not a denylist. mix_compile and mix_test already
  # run project code, so the risk this guards is not containment -- it is
  # `mix cmd`, `mix run -e` and `mix do`, which turn one tool into a shell.
  @mix_task_allowlist ~w(
    new format compile test clean help precommit
    deps.get deps.compile deps.tree deps.update deps.unlock
    ecto.create ecto.drop ecto.migrate ecto.rollback ecto.gen.migration ecto.setup
    phx.routes phx.gen.schema phx.gen.context phx.gen.html phx.gen.json phx.gen.live
  )

  # Generators are open-ended by nature; everything under these prefixes is
  # code generation, not execution.
  @mix_task_prefixes ~w(phx.gen. ecto.gen.)

  # Richest first. Each level is {name, sentences kept or nil for all, which
  # property descriptions to keep}. :full is the schemas exactly as written.
  @schema_levels [
    {:full, nil, :all},
    {:rich, 3, :required},
    {:lean, 2, :none},
    {:minimal, 1, :none}
  ]

  @doc """
  The richest form of `tools` whose schemas still fit `budget`.

  Compaction used to be all or nothing, which starved windows that had room
  to spare: a 16K profile was stripped exactly as hard as an 8K one while
  leaving ten thousand tokens unused, so detail the model needed -- that
  `mix_run new` scaffolds an umbrella child, what shape `args` takes -- was
  thrown away for nothing.

  Levels descend from the schemas as written, through three then two
  sentences, to one sentence with no property descriptions. The first level
  satisfying `Llm.Budget.schemas_crowd?/2` wins; if none does, the smallest
  is used, because a crowded window still needs tools.
  """
  @spec fit_schemas([map()], pos_integer()) :: [map()]
  def fit_schemas(tools, budget) when is_list(tools) and is_integer(budget) do
    Enum.find_value(@schema_levels, compact_schemas(tools), fn {_name, sentences, properties} ->
      candidate = apply_level(tools, sentences, properties)

      if not Llm.Budget.schemas_crowd?(candidate, budget), do: candidate
    end)
  end

  @doc """
  The smallest form: one sentence per tool, no property descriptions.

  Used when an image is in the request, where the picture itself takes the
  room this would otherwise price.
  """
  @spec compact_schemas([map()]) :: [map()]
  def compact_schemas(tools) when is_list(tools), do: apply_level(tools, 1, :none)

  defp apply_level(tools, _sentences = nil, :all), do: tools

  defp apply_level(tools, sentences, properties) do
    Enum.map(tools, fn tool ->
      required = get_in(tool, [:function, :parameters, :required]) || []

      tool
      |> update_in([:function, :parameters, :properties], fn props ->
        Map.new(props, fn {key, schema} ->
          {key, property_schema(schema, to_string(key) in required, properties)}
        end)
      end)
      |> update_in([:function, :description], &first_sentences(&1, sentences))
    end)
  end

  defp property_schema(schema, _required?, :all), do: schema
  defp property_schema(schema, true, :required), do: schema
  defp property_schema(schema, _required?, _mode), do: Map.delete(schema, :description)

  defp first_sentences(nil, _count), do: nil
  defp first_sentences(description, nil), do: description

  # A tool's description is what makes the model pick the right tool, so the
  # cut keeps whole sentences from the front rather than slicing mid-thought.
  defp first_sentences(description, count) when is_binary(description) do
    case String.split(description, ". ") do
      parts when length(parts) <= count ->
        description

      parts ->
        parts |> Enum.take(count) |> Enum.join(". ") |> Kernel.<>(".")
    end
  end

  @spec tools() :: [map()]
  def tools do
    [
      # Add to tools/0 list
      %{
        type: "function",
        function: %{
          name: "editor_patch_file",
          description:
            "Applies a search-and-replace patch to a file. More efficient than rewriting the whole file. The search text must match exactly (including whitespace). Returns the patched content for verification.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "File path to patch."},
              search: %{type: "string", description: "The exact text to find in the file."},
              replace: %{type: "string", description: "The text to replace the search text with."},
              all: %{
                type: "boolean",
                description:
                  "If true, replace all occurrences. If false (default), only replace the first."
              }
            },
            required: ["root", "path", "search", "replace"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_git_diff_stat",
          description:
            "Shows a compact summary of which files changed and how many insertions/deletions. Faster than full diff for understanding scope of changes. Paged: resume with start_line set to next_line.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "Optional file or directory path to limit."},
              ref: %{
                type: "string",
                description:
                  "Optional commit/branch to compare against HEAD. Defaults to HEAD (uncommitted changes)."
              },
              start_line: %{
                type: "integer",
                minimum: 1,
                description: "First line (default 1). Resume with next_line."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "mix_deps_get",
          description:
            "Runs mix deps.get to fetch and install project dependencies. Use this when dependencies are missing or need updating before compiling or running tests.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              timeout_ms: %{
                type: "integer",
                description:
                  "Maximum execution time in milliseconds. Defaults to 120000 (2 minutes)."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "mix_test",
          description:
            "Runs the Elixir test suite using mix test. Can run all tests, a specific test file, or a specific test at a line number. Returns test output including failures and errors. Use this to verify code changes work correctly.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{
                type: "string",
                description: "Optional test file path to run, e.g. test/my_app_test.exs"
              },
              line: %{
                type: "integer",
                description:
                  "Optional line number to run a specific test. Must be used with path."
              },
              timeout_ms: %{
                type: "integer",
                description:
                  "Maximum execution time in milliseconds. Defaults to 120000 (2 minutes)."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "mix_compile",
          description:
            "Compiles the Elixir project using mix compile. Returns compiler output including warnings and errors. Use this to check if code changes compile before running tests.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              warnings_as_errors: %{
                type: "boolean",
                description: "Treat warnings as errors. Defaults to false."
              },
              timeout_ms: %{
                type: "integer",
                description:
                  "Maximum execution time in milliseconds. Defaults to 60000 (1 minute)."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_git_diff",
          description:
            "Shows git diffs -- with no mode, only UNCOMMITTED changes (working tree vs HEAD). To see what a past commit changed, use mode 'commit' with a hash from editor_git_log. Optional path limits to a specific file or directory. Long diffs are paged: resume with start_line set to next_line until a page reports complete.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{
                type: "string",
                description: "Optional file or directory path to limit the diff."
              },
              mode: %{
                type: "string",
                enum: ["unstaged", "staged", "all", "commit", "between"],
                description:
                  "Diff mode: 'unstaged' (working tree vs index), 'staged' (index vs HEAD), 'all' (working tree vs HEAD, default), 'commit' (show specific commit, requires 'ref'), 'between' (diff two refs, requires 'ref' and 'ref2')."
              },
              ref: %{
                type: "string",
                description:
                  "Commit hash, branch, or tag. Required for 'commit' mode, first ref for 'between' mode."
              },
              ref2: %{
                type: "string",
                description: "Second ref for 'between' mode (commit hash, branch, or tag)."
              },
              start_line: %{
                type: "integer",
                minimum: 1,
                description: "First line (default 1). Resume with next_line."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_git_log",
          description:
            "Shows recent commits, newest first, each with hash, date (YYYY-MM-DD HH:MM) and subject. Use it first for questions about what changed today or recently. Optional path limits to commits touching a specific file.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "Optional file path to limit log entries."},
              limit: %{
                type: "integer",
                description: "Maximum number of commits to return. Defaults to 10."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_git_blame",
          description:
            "Shows who wrote specific lines and when. Useful for understanding why code looks the way it does.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "File path to blame."},
              start_line: %{type: "integer", description: "First line number to blame."},
              end_line: %{type: "integer", description: "Last line number to blame."}
            },
            required: ["root", "path", "start_line", "end_line"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_search_workspace",
          description:
            "Searches the whole workspace root for plain text. Use this first when the user asks to search but does not specify a path.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              query: %{
                type: "string",
                description: "Plain text query to search for."
              },
              case_sensitive: %{
                type: "boolean",
                description: "Whether matching should be case-sensitive. Defaults to false."
              },
              extensions: %{
                type: "array",
                items: %{type: "string"},
                description: "Omit to search all supported types, including .js and .mjs."
              },
              max_results: %{
                type: "integer",
                description: "Maximum number of matching lines to return. Defaults to 200."
              }
            },
            required: ["root", "query"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_find_symbol",
          description:
            "Finds where a function is defined and what its contract is - module, arity, kind, @spec, file, line range - without reading a file. Use first for anything spanning files. Module alone lists what it defines.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              name: %{
                type: "string",
                description:
                  "Function name on its own, no module and no arity, such as context_budget."
              },
              module: %{
                type: "string",
                description:
                  "Module name such as Llm.Budget. Give it alone to list every function the module defines."
              },
              arity: %{
                type: "integer",
                minimum: 0,
                description: "Keep only functions callable with this many arguments."
              },
              include_doc: %{
                type: "boolean",
                description:
                  "Include each @doc as well as its @spec. Defaults to false; specs alone are usually enough and cost far less."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_find_references",
          description:
            "Answers 'who calls X', 'what uses X', 'what breaks if I change X' - exhaustively, from the index, with each caller's file:line and the line of code itself. Never search text for callers. Covers calls, captures, aliases, imports, behaviours and delegates.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              module: %{
                type: "string",
                description: "The module being referred to, such as Llm.Budget."
              },
              function: %{
                type: "string",
                description:
                  "Narrow to references to this function. Omit to get every reference to the module."
              },
              arity: %{
                type: "integer",
                minimum: 0,
                description:
                  "Narrow to this arity. Drops alias and plain-mention references, which record no arity."
              },
              kind: %{
                type: "string",
                description:
                  "Keep only one kind of reference, such as call, capture, alias, import, behaviour or delegate. Omit for all kinds."
              },
              include_source: %{
                type: "boolean",
                description:
                  "Include the line of code at each reference, so you can see HOW each caller calls without opening any file. Defaults to true. Omitted automatically past 40 references."
              }
            },
            required: ["root", "module"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_read_symbol",
          description:
            "Reads one function's body, located by module and name instead of line number. Prefer over editor_read_file when you know the function. Ambiguous names return candidates to pick an arity from.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              module: %{
                type: "string",
                description: "Module that defines the function, such as Llm.Budget."
              },
              name: %{
                type: "string",
                description: "Function name on its own, such as context_budget."
              },
              arity: %{
                type: "integer",
                minimum: 0,
                description:
                  "Which clause group to read, when the name is defined more than once."
              },
              context_lines: %{
                type: "integer",
                minimum: 0,
                description:
                  "Extra lines to include on each side, for a nearby @doc or attribute. Defaults to 0."
              }
            },
            required: ["root", "module", "name"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_read_file",
          description:
            "Read a file or inclusive line range. Resume with start_line set to next_line.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              path: %{
                type: "string",
                description:
                  "File path to read. Prefer a path relative to root, such as apps/llm/lib/llm/client.ex."
              },
              start_line: %{type: "integer", minimum: 1, description: "First line (default 1)."},
              end_line: %{type: "integer", minimum: 1, description: "Last line, inclusive."},
              max_bytes: %{
                type: "integer",
                description: "Maximum bytes to read from start_line. Defaults to 200000."
              }
            },
            required: ["root", "path"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_workspace_languages",
          description:
            "Count languages and locate build manifests in a workspace or subdirectory. Counts cover one page.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string"},
              path: %{type: "string"},
              start_entry: %{type: "integer", minimum: 1}
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_source_outline",
          description:
            "List declarations, imports and calls with enclosing scopes and declaration line ranges for a source file. Verify with editor_read_file before citing.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string"},
              path: %{type: "string"},
              start_line: %{type: "integer", minimum: 1}
            },
            required: ["root", "path"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_search_source_symbols",
          description:
            "Searches Python and Tree-sitter-supported source files for a definition, call, or import by exact name. Returns scoped line-range candidates; read the source to verify. Use kind=call for possible callers.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              name: %{type: "string", description: "Exact symbol or call name, such as parse or Analyzer.parse."},
              path: %{type: "string", description: "Optional directory under the workspace root to narrow the search."},
              kind: %{
                type: "string",
                enum: ["definition", "call", "import", "all"],
                description: "Candidate kind. Defaults to definition."
              },
              max_files: %{type: "integer", minimum: 1, description: "Maximum files to inspect. Defaults to 500."},
              max_results: %{type: "integer", minimum: 1, description: "Maximum candidates to return. Defaults to 80."}
            },
            required: ["root", "name"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_list_files",
          description:
            "List files in a workspace directory. Resume with start_entry set to next_entry.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              path: %{
                type: "string",
                description: "Directory path to list. Defaults to ."
              },
              recursive: %{
                type: "boolean",
                description: "Whether to recurse into subdirectories. Defaults to true."
              },
              start_entry: %{type: "integer", minimum: 1, description: "First entry (default 1)."},
              max_entries: %{
                type: "integer",
                description: "Maximum number of files to return. Defaults to 500."
              },
              extensions: %{
                type: "array",
                items: %{type: "string"},
                description: "Omit to list all file types."
              }
            },
            required: ["root"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_hybrid_search",
          description:
            "Ranks workspace source chunks using exact terms, identifiers, and compatible local embeddings. Returns source paths and line ranges. If embeddings are disabled, indexed keyword matches still work.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              query: %{
                type: "string",
                description: "Question, error text, identifier, or code fragment to find."
              },
              limit: %{
                type: "integer",
                minimum: 1,
                maximum: 40,
                description: "Maximum source chunks to return."
              }
            },
            required: ["root", "query"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_search_text",
          description:
            "Searches source/text files inside a workspace root using plain text matching. Paths are workspace-clamped. No regex and no shell execution.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{
                type: "string",
                description: "Absolute workspace root directory."
              },
              path: %{
                type: "string",
                description: "Directory or file path to search. Defaults to ."
              },
              query: %{
                type: "string",
                description: "Plain text query to search for."
              },
              recursive: %{
                type: "boolean",
                description: "Whether to recurse into subdirectories. Defaults to true."
              },
              case_sensitive: %{
                type: "boolean",
                description: "Whether matching should be case-sensitive. Defaults to false."
              },
              extensions: %{
                type: "array",
                items: %{type: "string"},
                description: "Omit to search all supported types, including .js and .mjs."
              },
              max_results: %{
                type: "integer",
                description: "Maximum number of matching lines to return. Defaults to 200."
              }
            },
            required: ["root", "query"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_write_file",
          description: "Writes or overwrites a file inside the workspace root.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "File path to write."},
              content: %{
                type: "string",
                description: "The full text content to write to the file."
              }
            },
            required: ["root", "path", "content"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "mix_run",
          description:
            "Runs a mix task: `new` to scaffold a new app (in an umbrella, task \"new\" with args [\"apps/my_app\", \"--sup\"] creates a correctly wired child), `format` to format code you wrote, `precommit` to check it. Never hand-write a child app's mix.exs: an umbrella child needs build_path, config_path, deps_path and lockfile pointing at ../.., and `new` sets them for you. Run `format` before you finish.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              task: %{
                type: "string",
                description:
                  "Mix task name, e.g. new, format, precommit, deps.compile, clean, phx.gen.live."
              },
              args: %{
                type: "array",
                items: %{type: "string"},
                description:
                  "Arguments for the task, e.g. [\"apps/my_app\", \"--sup\"]. No absolute paths and no \"..\"."
              },
              timeout_ms: %{type: "integer", description: "Timeout in ms. Default 120000."}
            },
            required: ["root", "task"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_delete_path",
          description:
            "Deletes a file, or a directory when recursive is true. Use it to undo a file you created by mistake.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "Path to delete, relative to the root."},
              recursive: %{
                type: "boolean",
                description:
                  "If true, delete a directory and everything in it. Default false, which deletes a file or an empty directory only."
              }
            },
            required: ["root", "path"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_move_path",
          description:
            "Moves or renames a file or directory inside the workspace. Parent directories of the destination are created.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              from: %{type: "string", description: "Existing path, relative to the root."},
              to: %{type: "string", description: "Destination path, relative to the root."},
              overwrite: %{
                type: "boolean",
                description: "Replace the destination if it exists. Default false."
              }
            },
            required: ["root", "from", "to"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_create_directory",
          description:
            "Creates a directory and any missing parents. Writing a file already creates its parents, so this is for directories that must exist while still empty.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              path: %{type: "string", description: "Directory path, relative to the root."}
            },
            required: ["root", "path"]
          }
        }
      },
      %{
        type: "function",
        function: %{
          name: "editor_index_project",
          description:
            "Builds the project index that editor_find_symbol, editor_read_symbol and editor_find_references read. Run it when one of those reports not_indexed, then retry the search.",
          parameters: %{
            type: "object",
            properties: %{
              root: %{type: "string", description: "Absolute workspace root directory."},
              timeout_ms: %{type: "integer", description: "Timeout in ms. Default 300000."}
            },
            required: ["root"]
          }
        }
      }
    ]
  end

  def call("mix_test", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, path} <- optional_string(args, "path", nil),
         {:ok, line} <- optional_integer(args, "line", nil),
         {:ok, timeout_ms} <- positive_integer_arg(args, "timeout_ms", 120_000),
         {:ok, test_args} <- build_test_args(absolute_root, path, line),
         {:ok, output, exit_status, timed_out?} <-
           run_mix_task(absolute_root, "test", test_args, timeout_ms) do
      {:ok,
       %{
         root: absolute_root,
         path: path,
         line: line,
         exit_status: exit_status,
         timed_out: timed_out?,
         output: truncate_task_output(output)
       }}
    end
  end

  def call("mix_deps_get", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, timeout_ms} <- positive_integer_arg(args, "timeout_ms", 120_000),
         {:ok, output, exit_status, timed_out?} <-
           run_mix_task(absolute_root, "deps.get", [], timeout_ms) do
      {:ok,
       %{
         root: absolute_root,
         exit_status: exit_status,
         timed_out: timed_out?,
         output: truncate_task_output(output)
       }}
    end
  end

  def call("mix_compile", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, warnings_as_errors?} <- optional_boolean(args, "warnings_as_errors", false),
         {:ok, timeout_ms} <- positive_integer_arg(args, "timeout_ms", 60_000),
         compile_args <- build_compile_args(warnings_as_errors?),
         {:ok, output, exit_status, timed_out?} <-
           run_mix_task(absolute_root, "compile", compile_args, timeout_ms) do
      {:ok,
       %{
         root: absolute_root,
         warnings_as_errors: warnings_as_errors?,
         exit_status: exit_status,
         timed_out: timed_out?,
         output: truncate_task_output(output)
       }}
    end
  end

  def call("editor_git_diff", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         :ok <- ensure_git_repo(absolute_root),
         {:ok, path_arg} <- optional_string(args, "path", nil),
         {:ok, mode} <- optional_string(args, "mode", "all"),
         :ok <- validate_diff_mode(mode),
         {:ok, ref} <- optional_string(args, "ref", nil),
         {:ok, ref2} <- optional_string(args, "ref2", nil),
         :ok <- validate_diff_refs(mode, ref, ref2),
         {:ok, start_line} <- positive_integer_arg(args, "start_line", 1),
         {:ok, absolute_path} <- maybe_resolve_path(absolute_root, path_arg),
         {:ok, git_args} <- build_diff_args(mode, ref, ref2, absolute_path),
         {:ok, output, exit_status} <- run_git(absolute_root, git_args) do
      {:ok,
       Map.merge(
         %{
           root: absolute_root,
           path: path_arg,
           mode: mode,
           ref: ref,
           ref2: ref2,
           exit_status: exit_status
         },
         page_git_output(output, start_line)
       )}
    end
  end

  def call("editor_git_diff_stat", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         :ok <- ensure_git_repo(absolute_root),
         {:ok, path_arg} <- optional_string(args, "path", nil),
         {:ok, ref} <- optional_string(args, "ref", "HEAD"),
         {:ok, start_line} <- positive_integer_arg(args, "start_line", 1),
         {:ok, absolute_path} <- maybe_resolve_path(absolute_root, path_arg),
         {:ok, output, exit_status} <-
           run_git(absolute_root, ["diff", "--stat", ref] ++ path_args(absolute_path)) do
      {:ok,
       Map.merge(
         %{
           root: absolute_root,
           path: path_arg,
           ref: ref,
           exit_status: exit_status
         },
         page_git_output(output, start_line)
       )}
    end
  end

  def call("editor_git_log", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         :ok <- ensure_git_repo(absolute_root),
         {:ok, path_arg} <- optional_string(args, "path", nil),
         {:ok, limit} <- positive_integer_arg(args, "limit", 10),
         {:ok, absolute_path} <- maybe_resolve_path(absolute_root, path_arg),
         {:ok, output, exit_status} <-
           run_git(
             absolute_root,
             ["log", @git_log_format, "--date=format:%Y-%m-%d %H:%M", "-#{limit}"] ++
               path_args(absolute_path)
           ) do
      {:ok,
       %{
         root: absolute_root,
         path: path_arg,
         limit: limit,
         exit_status: exit_status,
         commits: parse_git_log(output)
       }}
    end
  end

  def call("editor_git_blame", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, start_line} <- positive_integer_arg(args, "start_line", 1),
         {:ok, end_line} <- positive_integer_arg(args, "end_line", start_line),
         :ok <- validate_line_range(start_line, end_line),
         {:ok, absolute_root} <- workspace_root(root),
         :ok <- ensure_git_repo(absolute_root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, output, exit_status} <-
           run_git(absolute_root, [
             "blame",
             "-L",
             "#{start_line},#{end_line}",
             "--",
             absolute_path
           ]) do
      {:ok,
       %{
         root: absolute_root,
         path: Path.relative_to(absolute_path, absolute_root),
         start_line: start_line,
         end_line: end_line,
         exit_status: exit_status,
         blame: truncate_git_output(output)
       }}
    end
  end

  @spec call(tool_name(), tool_args()) :: tool_result()
  def call("editor_search_workspace", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, query} <- required_string(args, "query"),
         {:ok, case_sensitive?} <- optional_boolean(args, "case_sensitive", false),
         {:ok, max_results} <- positive_integer_arg(args, "max_results", 200),
         {:ok, extensions} <- optional_extensions(args),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, stat} <- file_stat(absolute_root),
         {:ok, matches, truncated?} <-
           search_text(
             absolute_root,
             absolute_root,
             stat,
             query,
             true,
             case_sensitive?,
             search_extensions(extensions),
             max_results
           ) do
      {:ok,
       %{
         root: absolute_root,
         path: ".",
         absolute_path: absolute_root,
         query: query,
         recursive: true,
         case_sensitive: case_sensitive?,
         extensions: search_extensions(extensions),
         count: length(matches),
         truncated: truncated?,
         matches: matches
       }}
    end
  end

  def call("editor_workspace_languages", args) when is_map(args) do
    query = args |> Map.take(~w(root path start_entry)) |> Map.put("max_entries", 1000)

    with {:ok, page} <- call("editor_list_files", query) do
      paths = Enum.map(page.files, & &1.path)
      known = Enum.filter(paths, &Llm.SourceTypes.indexable?/1)

      manifests =
        Enum.filter(paths, fn path ->
          Path.basename(path) in ~w(mix.exs package.json pyproject.toml requirements.txt Cargo.toml
          CMakeLists.txt Makefile Dockerfile go.mod pom.xml build.gradle build.gradle.kts Gemfile) or
            String.ends_with?(String.downcase(path), ~w(.csproj .fsproj .sln .uproject))
        end)

      {:ok,
       %{
         languages: Enum.frequencies_by(known, &Llm.SourceTypes.language/1),
         files_scanned: length(paths),
         unclassified: length(paths) - length(known),
         manifests: Enum.take(manifests, 32),
         manifest_count: length(manifests),
         truncated: page.truncated,
         next_entry: page.next_entry
       }}
    end
  end

  def call("editor_source_outline", args) when is_map(args) do
    query = args |> Map.take(~w(root path start_line)) |> Map.put("max_bytes", 48_000)

    with {:ok, path} <- required_string(query, "path"),
         true <- Llm.SourceTypes.code?(path),
         {:ok, page} <- call("editor_read_file", query),
         true <- String.valid?(page.content) do
      lines = String.split(page.content, "\n")
      lines = if page.truncated, do: Enum.drop(lines, -1), else: lines

      hits =
        lines
        |> Enum.with_index(page.start_line)
        |> Enum.filter(fn {line, _} -> declaration_candidate?(line) end)
        |> Enum.take(41)

      next = if length(hits) > 40, do: elem(List.last(hits), 1), else: page.next_line

      candidates =
        for {line, n} <- Enum.take(hits, 40), do: %{line: n, preview: String.trim(line)}

      result = %{
        path: page.path,
        language: Llm.SourceTypes.language(page.path),
        candidates: candidates,
        next_line: next,
        truncated: page.truncated or length(hits) > 40
      }

      {:ok, Map.merge(result, parsed_outline(page))}
    else
      false ->
        {:error, %{error: "unsupported_source", message: "Expected a recognized UTF-8 code file"}}

      error ->
        error
    end
  end

  def call("editor_search_source_symbols", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, name} <- required_string(args, "name"),
         {:ok, kind} <- optional_string(args, "kind", "definition"),
         :ok <- validate_source_symbol_kind(kind),
         {:ok, path} <- optional_string(args, "path", "."),
         {:ok, max_files} <- positive_integer_arg(args, "max_files", 500),
         {:ok, max_results} <- positive_integer_arg(args, "max_results", 80),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, stat} <- file_stat(absolute_path),
         :ok <- directory?(stat) do
      {:ok,
       source_symbol_search(
         absolute_root,
         absolute_path,
         name,
         kind,
         max_files,
         max_results
       )}
    end
  end

  def call("editor_list_files", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         # Safety net: force real workspace root if placeholder detected
         absolute_root <-
           if(String.contains?(root, "path/to/your") or root == ".", do: File.cwd!(), else: root),
         {:ok, absolute_root} <- workspace_root(absolute_root),
         {:ok, path} <- optional_string(args, "path", "."),
         {:ok, recursive?} <- optional_boolean(args, "recursive", true),
         {:ok, start} <- positive_integer_arg(args, "start_entry", 1),
         {:ok, max_entries} <- positive_integer_arg(args, "max_entries", 500),
         {:ok, extensions} <- optional_extensions(args),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, stat} <- file_stat(absolute_path),
         :ok <- directory?(stat),
         {:ok, files, truncated?} <-
           list_files(
             absolute_root,
             absolute_path,
             recursive?,
             extensions,
             start - 1 + max_entries
           ) do
      files = Enum.drop(files, start - 1)

      {:ok,
       %{
         root: absolute_root,
         path: Path.relative_to(absolute_path, absolute_root),
         absolute_path: absolute_path,
         recursive: recursive?,
         max_entries: max_entries,
         start_entry: start,
         next_entry: if(truncated?, do: start + length(files)),
         extensions: extensions,
         count: length(files),
         truncated: truncated?,
         files: files
       }}
    end
  end

  def call("editor_search_text", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, query} <- required_string(args, "query"),
         :ok <- reject_regex_query(query),
         {:ok, path} <- optional_string(args, "path", "."),
         {:ok, recursive?} <- optional_boolean(args, "recursive", true),
         {:ok, case_sensitive?} <- optional_boolean(args, "case_sensitive", false),
         {:ok, max_results} <- positive_integer_arg(args, "max_results", 200),
         {:ok, extensions} <- optional_extensions(args),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, stat} <- file_stat(absolute_path),
         {:ok, matches, truncated?} <-
           search_text(
             absolute_root,
             absolute_path,
             stat,
             query,
             recursive?,
             case_sensitive?,
             search_extensions(extensions),
             max_results
           ) do
      {:ok,
       %{
         root: absolute_root,
         path: Path.relative_to(absolute_path, absolute_root),
         absolute_path: absolute_path,
         query: query,
         recursive: recursive?,
         case_sensitive: case_sensitive?,
         extensions: search_extensions(extensions),
         count: length(matches),
         truncated: truncated?,
         matches: matches
       }}
    end
  end

  def call("echo_hello_world", args) when is_map(args) do
    {:ok,
     %{
       command: "echo Hello World",
       stdout: "Hello World",
       exit_status: 0
     }}
  end

  def call("editor_find_symbol", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, name} <- optional_string(args, "name", nil),
         {:ok, module} <- optional_string(args, "module", nil),
         {:ok, arity} <- optional_non_negative_integer(args, "arity"),
         {:ok, include_doc} <- optional_boolean(args, "include_doc", false),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, hits} <- index_lookup(absolute_root, module, name, arity) do
      {:ok,
       %{
         root: absolute_root,
         module: module,
         name: name,
         arity: arity,
         count: length(hits),
         symbols: Enum.map(hits, &symbol_summary(&1, include_doc))
       }}
    end
  end

  def call("editor_hybrid_search", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, query} <- required_string(args, "query"),
         {:ok, parsed_limit} <- optional_non_negative_integer(args, "limit"),
         limit = parsed_limit || 12,
         true <- limit in 1..40,
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, chunks} <- Llm.ProjectIndex.hybrid_search(absolute_root, query, limit) do
      {:ok, %{root: absolute_root, count: length(chunks), chunks: chunks}}
    else
      {:error, reason} -> {:error, index_error(reason)}
      false -> {:error, %{error: "invalid_argument", argument: "limit"}}
    end
  end

  def call("editor_find_references", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, module} <- required_string(args, "module"),
         {:ok, function} <- optional_string(args, "function", nil),
         {:ok, arity} <- optional_non_negative_integer(args, "arity"),
         {:ok, kind} <- optional_string(args, "kind", nil),
         {:ok, with_source?} <- optional_boolean(args, "include_source", true),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, hits} <- index_references(absolute_root, module, function, arity) do
      hits = if kind, do: Enum.filter(hits, &(&1.kind == kind)), else: hits

      # A reference without its source line forces a file read per caller to
      # see how it actually calls, which is what the index exists to avoid.
      # Each file is read once no matter how many references it holds.
      sources =
        if with_source? and length(hits) <= @max_source_references,
          do: reference_sources(hits, absolute_root),
          else: %{}

      {:ok,
       %{
         root: absolute_root,
         module: module,
         function: function,
         arity: arity,
         kind: kind,
         count: length(hits),
         kinds: hits |> Enum.map(& &1.kind) |> Enum.frequencies(),
         source_omitted:
           with_source? and length(hits) > @max_source_references and
             "more than #{@max_source_references} references; narrow with function, arity or kind to see source lines",
         references: Enum.map(hits, &reference_entry(&1, sources))
       }}
    end
  end

  def call("editor_read_symbol", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, module} <- required_string(args, "module"),
         {:ok, name} <- required_string(args, "name"),
         {:ok, arity} <- optional_non_negative_integer(args, "arity"),
         {:ok, padding} <- optional_integer(args, "context_lines", 0),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, hits} <- index_lookup(absolute_root, module, name, arity),
         {:ok, symbol} <- one_symbol(hits, module, name),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, symbol.path),
         {:ok, first, last} <- symbol_line_range(symbol, max(padding, 0)),
         {:ok, content, truncated?} <- read_limited(absolute_path, 200_000, first, last) do
      lines =
        length(:binary.matches(content, "\n")) +
          if(content == "" or String.ends_with?(content, "\n"), do: 0, else: 1)

      partial? = truncated? and not String.ends_with?(content, "\n")

      # start_line/end_line/next_line/returned_bytes/truncated are the paging
      # contract Llm.ToolLoop.Page expects of any result carrying :content --
      # it rebuilds the result with %{result | ...}, which needs every key to
      # exist already. end_line comes from the content actually returned, not
      # from the symbol's recorded span, so a clipped read reports what it
      # really sent.
      {:ok,
       %{
         path: Path.relative_to(absolute_path, absolute_root),
         module: symbol.module,
         name: symbol.name,
         arity: symbol.arity,
         arities: Map.get(symbol, :arities, []),
         kind: symbol.kind,
         visibility: symbol.visibility,
         spec: symbol.spec,
         start_line: first,
         end_line: first + lines - 1,
         next_line: if(truncated? and not partial?, do: first + lines),
         returned_bytes: byte_size(content),
         truncated: truncated?,
         content: content
       }}
    end
  end

  def call("editor_read_file", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, max_bytes} <- max_bytes(args),
         {:ok, first} <- positive_integer_arg(args, "start_line", 1),
         {:ok, last} <- positive_integer_arg(args, "end_line", first + max_bytes),
         :ok <- validate_line_range(first, last),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, stat} <- file_stat(absolute_path),
         :ok <- regular_file?(stat),
         {:ok, content, truncated?} <- read_limited(absolute_path, max_bytes, first, last) do
      lines =
        length(:binary.matches(content, "\n")) +
          if(content == "" or String.ends_with?(content, "\n"), do: 0, else: 1)

      partial? = truncated? and not String.ends_with?(content, "\n")

      {:ok,
       %{
         path: Path.relative_to(absolute_path, absolute_root),
         absolute_path: absolute_path,
         root: absolute_root,
         byte_size: stat.size,
         start_line: first,
         end_line: first + lines - 1,
         next_line: if(truncated? and not partial?, do: first + lines),
         returned_bytes: byte_size(content),
         truncated: truncated?,
         content: content
       }}
    end
  end

  def call("editor_write_file", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, content} <- required_string(args, "content"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path) do
      # Ensure the directory exists
      File.mkdir_p!(Path.dirname(absolute_path))

      case File.write(absolute_path, content) do
        :ok ->
          {:ok,
           %{
             path: Path.relative_to(absolute_path, absolute_root),
             bytes_written: byte_size(content)
           }}

        {:error, reason} ->
          {:error, %{error: "file_write_failed", reason: inspect(reason)}}
      end
    end
  end

  def call("editor_patch_file", args) when is_map(args), do: patch_file(args)

  def call("mix_run", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, task} <- required_string(args, "task"),
         {:ok, absolute_root} <- workspace_root(root),
         :ok <- allowed_mix_task(task),
         {:ok, task_args} <- mix_task_args(args),
         {:ok, timeout_ms} <- positive_integer_arg(args, "timeout_ms", 120_000),
         {:ok, output, exit_status, timed_out?} <-
           run_mix_task(absolute_root, task, task_args, timeout_ms) do
      {:ok,
       %{
         root: absolute_root,
         task: task,
         args: task_args,
         exit_status: exit_status,
         timed_out: timed_out?,
         output: truncate_task_output(output)
       }}
    end
  end

  def call("editor_delete_path", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, recursive?} <- optional_boolean(args, "recursive", false),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         :ok <- deletable?(absolute_root, absolute_path) do
      delete_path(absolute_root, absolute_path, recursive?)
    end
  end

  def call("editor_move_path", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, from} <- required_string(args, "from"),
         {:ok, to} <- required_string(args, "to"),
         {:ok, overwrite?} <- optional_boolean(args, "overwrite", false),
         {:ok, absolute_root} <- workspace_root(root),
         # Both ends are clamped: a destination outside the root would walk a
         # file out of the workspace just as surely as a source would.
         {:ok, absolute_from} <- resolve_inside_root(absolute_root, from),
         {:ok, absolute_to} <- resolve_inside_root(absolute_root, to),
         :ok <- deletable?(absolute_root, absolute_from),
         :ok <- movable_destination(absolute_to, overwrite?) do
      File.mkdir_p!(Path.dirname(absolute_to))

      case File.rename(absolute_from, absolute_to) do
        :ok ->
          {:ok,
           %{
             from: Path.relative_to(absolute_from, absolute_root),
             to: Path.relative_to(absolute_to, absolute_root)
           }}

        {:error, reason} ->
          {:error, %{error: "move_failed", reason: inspect(reason)}}
      end
    end
  end

  def call("editor_create_directory", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path) do
      case File.mkdir_p(absolute_path) do
        :ok -> {:ok, %{path: Path.relative_to(absolute_path, absolute_root), created: true}}
        {:error, reason} -> {:error, %{error: "mkdir_failed", reason: inspect(reason)}}
      end
    end
  end

  def call("editor_index_project", args) when is_map(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, timeout_ms} <- positive_integer_arg(args, "timeout_ms", 300_000) do
      task = Task.async(fn -> Llm.ProjectIndex.build_index(absolute_root) end)

      case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, summary}} ->
          {:ok, Map.put(summary, :root, absolute_root)}

        {:ok, {:error, reason}} ->
          index_error(reason)

        nil ->
          {:error,
           %{
             error: "index_timed_out",
             reason: "indexing exceeded #{timeout_ms}ms and was stopped"
           }}

        {:exit, reason} ->
          {:error, %{error: "index_crashed", reason: inspect(reason)}}
      end
    end
  end

  def call(name, args) when is_binary(name) and is_map(args) do
    {:error,
     %{
       error: "unknown_tool",
       tool: name
     }}
  end

  # --- Private Helpers ---

  defp reject_regex_query(query) when is_binary(query) do
    if regex_like_query?(query) do
      {:error,
       %{
         error: "regex_not_supported",
         message:
           "editor_search_text uses plain text matching only. For comments, line patterns, or regex-style inspection, use editor_read_file and inspect the returned file contents."
       }}
    else
      :ok
    end
  end

  defp regex_like_query?(query) do
    String.contains?(query, ["^", "$", ".*", "\\d", "\\s", "\\w", "[", "]", "|"])
  end

  # -- Project index -----------------------------------------------------------
  #
  # Llm.ProjectIndex is a port: with no store configured every call comes back
  # {:error, :unavailable}. That is the normal state when the editor's Postgres
  # index has not been built, so the model is told what to use instead rather
  # than being left to guess that the tool is broken.

  defp index_lookup(_root, nil, nil, _arity) do
    {:error,
     %{
       error: "missing_argument",
       argument: "name",
       detail: "Give name, module, or both. Module alone lists everything it defines."
     }}
  end

  defp index_lookup(root, module, nil, arity) do
    case Llm.ProjectIndex.list_functions(root, module) do
      {:ok, hits} -> {:ok, filter_arity(hits, arity)}
      {:error, reason} -> {:error, index_error(reason)}
    end
  end

  defp index_lookup(root, module, name, arity) do
    case Llm.ProjectIndex.find_symbols(root, module, name, arity) do
      {:ok, hits} -> {:ok, hits}
      {:error, reason} -> {:error, index_error(reason)}
    end
  end

  # Dense on purpose: these results are read inside a tool-loop budget, so
  # "path:line" beats two fields and "Mod.fun" beats two more.
  defp reference_entry(hit, sources) do
    entry = %{
      from: from_label(hit),
      kind: hit.kind,
      at: "#{hit.path}:#{hit.line}"
    }

    case source_line(sources, hit) do
      nil -> entry
      line -> Map.put(entry, :source, line)
    end
  end

  defp from_label(%{from_module: nil}), do: "(module level)"
  defp from_label(%{from_module: module, from_function: nil}), do: module
  defp from_label(%{from_module: module, from_function: function}), do: "#{module}.#{function}"

  defp source_line(sources, %{path: path, line: line}) when is_integer(line) and line > 0 do
    with lines when is_list(lines) <- Map.get(sources, path),
         text when is_binary(text) <- Enum.at(lines, line - 1) do
      case String.trim(text) do
        "" -> nil
        trimmed -> trimmed
      end
    else
      _unavailable -> nil
    end
  end

  defp source_line(_sources, _hit), do: nil

  defp reference_sources(hits, absolute_root) do
    hits
    |> Enum.map(& &1.path)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn path, acc ->
      with {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
           {:ok, content} <- File.read(absolute_path) do
        Map.put(acc, path, String.split(content, "\n"))
      else
        _unreadable -> acc
      end
    end)
  end

  defp index_references(root, module, function, arity) do
    case Llm.ProjectIndex.find_references(root, module, function, arity) do
      {:ok, hits} -> {:ok, hits}
      {:error, reason} -> {:error, index_error(reason)}
    end
  end

  defp filter_arity(hits, nil), do: hits

  defp filter_arity(hits, arity) do
    Enum.filter(hits, fn hit ->
      hit.arity == arity or arity in Map.get(hit, :arities, [])
    end)
  end

  defp index_error(:unavailable) do
    %{
      error: "index_unavailable",
      detail:
        "The project index is not configured or has not been built for this workspace. " <>
          "Use editor_search_text or editor_search_workspace to find the symbol instead."
    }
  end

  defp index_error(:not_indexed) do
    %{
      error: "not_indexed",
      detail:
        "This workspace has no index yet. Use editor_search_text or editor_search_workspace instead."
    }
  end

  defp index_error({:store_failed, message}),
    do: %{error: "index_failed", detail: message}

  defp index_error(reason),
    do: %{error: "index_failed", detail: inspect(reason)}

  defp symbol_summary(hit, include_doc?) do
    summary = %{
      module: hit.module,
      name: hit.name,
      arity: hit.arity,
      arities: Map.get(hit, :arities, []),
      kind: hit.kind,
      visibility: hit.visibility,
      spec: hit.spec,
      delegate_to: Map.get(hit, :delegate_to),
      path: hit.path,
      start_line: hit.start_line,
      def_line: Map.get(hit, :def_line),
      end_line: hit.end_line
    }

    if include_doc?, do: Map.put(summary, :doc, Map.get(hit, :doc)), else: summary
  end

  defp one_symbol([], module, name) do
    {:error,
     %{
       error: "symbol_not_found",
       detail:
         "#{module}.#{name} is not in the index. Check the module spelling, or use " <>
           "editor_find_symbol with name alone to see which modules define it."
     }}
  end

  defp one_symbol([symbol], _module, _name), do: {:ok, symbol}

  # More than one clause group under the same name: let the model pick rather
  # than reading an arbitrary one.
  defp one_symbol(symbols, module, name) do
    {:error,
     %{
       error: "ambiguous_symbol",
       detail: "#{module}.#{name} has several definitions. Repeat the call with an arity.",
       candidates:
         Enum.map(symbols, fn symbol ->
           %{arity: symbol.arity, kind: symbol.kind, spec: symbol.spec, path: symbol.path}
         end)
     }}
  end

  defp symbol_line_range(%{start_line: start_line, end_line: end_line}, padding)
       when is_integer(start_line) and is_integer(end_line) do
    {:ok, max(start_line - padding, 1), end_line + padding}
  end

  # An older index row, or a kind the indexer records without a span.
  defp symbol_line_range(symbol, _padding) do
    {:error,
     %{
       error: "no_line_range",
       detail:
         "The index has no line range for #{symbol.module}.#{symbol.name}. " <>
           "Read #{symbol.path} with editor_read_file instead."
     }}
  end

  defp optional_non_negative_integer(args, key) do
    case Map.get(args, key) || Map.get(args, String.to_atom(key)) do
      nil ->
        {:ok, nil}

      value when is_integer(value) and value >= 0 ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} when parsed >= 0 -> {:ok, parsed}
          _other -> {:error, %{error: "invalid_argument", argument: key}}
        end

      _other ->
        {:error, %{error: "invalid_argument", argument: key}}
    end
  end

  defp required_string(args, key) do
    value = Map.get(args, key) || Map.get(args, String.to_atom(key))

    case value do
      value when is_binary(value) ->
        value = String.trim(value)

        if value == "" do
          {:error, %{error: "blank_argument", argument: key}}
        else
          {:ok, value}
        end

      _other ->
        {:error, %{error: "missing_argument", argument: key}}
    end
  end

  defp max_bytes(args) do
    value = Map.get(args, "max_bytes") || Map.get(args, :max_bytes) || @default_max_read_bytes

    cond do
      is_integer(value) and value > 0 ->
        {:ok, value}

      is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} when parsed > 0 -> {:ok, parsed}
          _other -> {:error, %{error: "invalid_argument", argument: "max_bytes"}}
        end

      true ->
        {:error, %{error: "invalid_argument", argument: "max_bytes"}}
    end
  end

  @workspace_root_key :llm_tool_trusted_workspace_root

  @doc """
  Runs `fun` with `root` as the trusted workspace root for tool calls made in
  this process. `Llm.ToolLoop` uses it to scope tools to the editor's open
  project, so the model cannot pass a wider `root` (such as the home folder).

  `LLM_TOOL_WORKSPACE_ROOT`, when set, still takes precedence. With neither
  set, every file tool is denied.
  """
  @spec with_workspace_root(String.t() | nil, (-> result)) :: result when result: term()
  def with_workspace_root(nil, fun) when is_function(fun, 0), do: fun.()

  def with_workspace_root(root, fun) when is_binary(root) and is_function(fun, 0) do
    previous = Process.get(@workspace_root_key)
    Process.put(@workspace_root_key, root)

    try do
      fun.()
    after
      if previous,
        do: Process.put(@workspace_root_key, previous),
        else: Process.delete(@workspace_root_key)
    end
  end

  defp trusted_workspace_root do
    case System.get_env("LLM_TOOL_WORKSPACE_ROOT") do
      configured when is_binary(configured) and configured != "" -> configured
      _unset -> Process.get(@workspace_root_key)
    end
  end

  @doc "Check the configured workspace boundary including symlink components."
  @spec allowed_workspace?(String.t()) :: boolean()
  def allowed_workspace?(root) do
    with_workspace_root(root, fn -> match?({:ok, _}, workspace_root(root)) end)
  end

  defp workspace_root(root) do
    absolute_root = root |> Path.expand() |> Path.absname()

    case trusted_workspace_root() do
      configured when is_binary(configured) and configured != "" ->
        trusted_root = Path.expand(configured)

        cond do
          Path.type(configured) != :absolute ->
            {:error, %{error: "trusted_workspace_root_not_absolute"}}

          not File.dir?(trusted_root) ->
            {:error, %{error: "trusted_workspace_root_not_found"}}

          not inside_root?(trusted_root, absolute_root) ->
            {:error, %{error: "workspace_root_denied", root: absolute_root}}

          true ->
            with :ok <- reject_symlink_components(trusted_root),
                 :ok <- reject_symlink_components(absolute_root),
                 true <-
                   File.dir?(absolute_root) or
                     {:error, %{error: "workspace_root_not_found", root: absolute_root}} do
              {:ok, absolute_root}
            end
        end

      _ ->
        {:error, %{error: "trusted_workspace_root_not_configured"}}
    end
  end

  defp resolve_inside_root(absolute_root, path) do
    absolute_path =
      path
      |> Path.expand(absolute_root)
      |> Path.absname()

    if inside_root?(absolute_root, absolute_path) do
      with :ok <- reject_symlink_components(absolute_path) do
        {:ok, absolute_path}
      end
    else
      {:error,
       %{
         error: "path_outside_workspace",
         root: absolute_root,
         path: path,
         resolved_path: absolute_path
       }}
    end
  end

  defp inside_root?(absolute_root, absolute_path) do
    absolute_path == absolute_root or String.starts_with?(absolute_path, absolute_root <> "/")
  end

  # Check existing components, including ancestors and the final file. Missing
  # components are allowed so editor_write_file can create a new nested path.
  defp reject_symlink_components(absolute_path) do
    [filesystem_root | segments] = Path.split(absolute_path)

    segments
    |> Enum.reduce_while({:ok, filesystem_root}, fn segment, {:ok, current} ->
      candidate = Path.join(current, segment)

      case File.lstat(candidate) do
        {:ok, %File.Stat{type: :symlink}} ->
          {:halt, {:error, %{error: "symlink_path_denied", path: candidate}}}

        {:ok, _stat} ->
          {:cont, {:ok, candidate}}

        {:error, :enoent} ->
          {:cont, {:ok, candidate}}

        {:error, reason} ->
          {:halt,
           {:error, %{error: "path_check_failed", path: candidate, reason: inspect(reason)}}}
      end
    end)
    |> case do
      {:ok, _path} -> :ok
      {:error, _} = error -> error
    end
  end

  defp file_stat(path) do
    case File.lstat(path) do
      {:ok, stat} ->
        {:ok, stat}

      {:error, reason} ->
        {:error,
         %{
           error: "file_stat_failed",
           path: path,
           reason: inspect(reason)
         }}
    end
  end

  defp regular_file?(%File.Stat{type: :regular}), do: :ok

  defp regular_file?(%File.Stat{type: type}) do
    {:error,
     %{
       error: "not_a_regular_file",
       type: inspect(type)
     }}
  end

  # Seek in bounded blocks so a range can begin beyond the byte allowance.
  defp read_limited(path, max_bytes, first, last) do
    case File.open(path, [:read, :binary], fn io ->
           with :ok <- skip_lines(io, first - 1) do
             case IO.binread(io, max_bytes + 1) do
               :eof -> {:ok, "", false}
               {:error, reason} -> {:error, reason}
               data -> take_lines(data, max_bytes, last - first + 1)
             end
           end
         end) do
      {:ok, {:error, reason}} ->
        {:error, %{error: "file_read_failed", path: path, reason: inspect(reason)}}

      {:ok, result} ->
        result

      {:error, reason} ->
        {:error, %{error: "file_open_failed", path: path, reason: inspect(reason)}}
    end
  end

  defp skip_lines(_io, 0), do: :ok

  defp skip_lines(io, count) do
    case IO.binread(io, 65_536) do
      :eof ->
        {:error, :start_line_beyond_eof}

      {:error, reason} ->
        {:error, reason}

      block ->
        breaks = :binary.matches(block, "\n")

        case Enum.at(breaks, count - 1) do
          nil ->
            skip_lines(io, count - length(breaks))

          {offset, 1} ->
            with {:ok, _} <- :file.position(io, {:cur, offset + 1 - byte_size(block)}), do: :ok
        end
    end
  end

  defp take_lines(data, max_bytes, count) do
    breaks = :binary.matches(data, "\n")

    size =
      case Enum.at(breaks, count - 1) do
        {offset, 1} when offset < max_bytes ->
          offset + 1

        _ when byte_size(data) <= max_bytes ->
          byte_size(data)

        _ ->
          # Leave the partial line for the next page when possible.
          case Enum.find(Enum.reverse(breaks), fn {index, _} -> index < max_bytes end) do
            {offset, _} -> offset + 1
            nil -> max_bytes
          end
      end

    content = binary_part(data, 0, size)

    case :unicode.characters_to_binary(content) do
      text when is_binary(text) -> {:ok, text, size < byte_size(data)}
      {:incomplete, text, _} when size < byte_size(data) -> {:ok, text, true}
      _ -> {:error, :invalid_utf8}
    end
  end

  defp optional_string(args, key, default) do
    value = Map.get(args, key) || Map.get(args, String.to_atom(key)) || default

    case value do
      nil ->
        {:ok, default}

      value when is_binary(value) ->
        value = String.trim(value)

        if value == "" do
          {:ok, default}
        else
          {:ok, value}
        end

      _other ->
        {:error, %{error: "invalid_argument", argument: key}}
    end
  end

  defp optional_boolean(args, key, default) do
    # `Map.get(args, key) || Map.get(args, atom)` cannot see `false`: a caller's
    # explicit false is falsy, so it fell through to the default. Harmless
    # where the default is already false, but it meant `recursive: false` was
    # silently ignored by editor_list_files and editor_search_text -- a request
    # for one level always walked the whole tree.
    value =
      if Map.has_key?(args, key),
        do: Map.get(args, key),
        else: Map.get(args, String.to_atom(key))

    case value do
      nil -> {:ok, default}
      value when is_boolean(value) -> {:ok, value}
      "true" -> {:ok, true}
      "false" -> {:ok, false}
      _other -> {:error, %{error: "invalid_argument", argument: key}}
    end
  end

  defp positive_integer_arg(args, key, default) do
    value = Map.get(args, key) || Map.get(args, String.to_atom(key)) || default

    cond do
      is_integer(value) and value > 0 ->
        {:ok, value}

      is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} when parsed > 0 -> {:ok, parsed}
          _other -> {:error, %{error: "invalid_argument", argument: key}}
        end

      true ->
        {:error, %{error: "invalid_argument", argument: key}}
    end
  end

  defp optional_extensions(args) do
    value = Map.get(args, "extensions") || Map.get(args, :extensions) || []

    case value do
      extensions when is_list(extensions) ->
        extensions =
          extensions
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(fn ext ->
            if String.starts_with?(ext, ".") do
              ext
            else
              "." <> ext
            end
          end)
          |> Enum.uniq()

        {:ok, extensions}

      _other ->
        {:error, %{error: "invalid_argument", argument: "extensions"}}
    end
  end

  defp directory?(%File.Stat{type: :directory}), do: :ok

  defp directory?(%File.Stat{type: type}) do
    {:error,
     %{
       error: "not_a_directory",
       type: inspect(type)
     }}
  end

  defp list_files(root, start_dir, recursive?, extensions, max_entries) do
    case collect_files(root, start_dir, recursive?, extensions, max_entries, []) do
      {:ok, files, truncated?} ->
        {:ok, Enum.reverse(files), truncated?}

      {:error, error} ->
        {:error, error}
    end
  end

  defp collect_files(_root, _dir, _recursive?, _extensions, max_entries, acc)
       when length(acc) >= max_entries do
    {:ok, acc, true}
  end

  defp collect_files(root, dir, recursive?, extensions, max_entries, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while({:ok, acc, false}, fn name, {:ok, current_acc, _truncated?} ->
          cond do
            length(current_acc) >= max_entries ->
              {:halt, {:ok, current_acc, true}}

            excluded_directory?(name) ->
              {:cont, {:ok, current_acc, false}}

            true ->
              path = Path.join(dir, name)

              case File.lstat(path) do
                {:ok, %File.Stat{type: :regular, size: size}} ->
                  if file_extension_allowed?(path, extensions) do
                    file = %{
                      path: Path.relative_to(path, root),
                      byte_size: size
                    }

                    {:cont, {:ok, [file | current_acc], false}}
                  else
                    {:cont, {:ok, current_acc, false}}
                  end

                {:ok, %File.Stat{type: :directory}} ->
                  cond do
                    not recursive? ->
                      {:cont, {:ok, current_acc, false}}

                    true ->
                      case collect_files(
                             root,
                             path,
                             recursive?,
                             extensions,
                             max_entries,
                             current_acc
                           ) do
                        {:ok, next_acc, true} -> {:halt, {:ok, next_acc, true}}
                        {:ok, next_acc, false} -> {:cont, {:ok, next_acc, false}}
                        {:error, _error} -> {:cont, {:ok, current_acc, false}}
                      end
                  end

                {:ok, _stat} ->
                  {:cont, {:ok, current_acc, false}}

                {:error, _reason} ->
                  {:cont, {:ok, current_acc, false}}
              end
          end
        end)

      {:error, _reason} ->
        {:ok, acc, false}
    end
  end

  defp excluded_directory?(name) do
    name in [
      ".git",
      ".elixir_ls",
      ".cache",
      ".codex",
      "_build",
      "deps",
      "node_modules",
      "cover",
      "tmp",
      "log",
      "logs",
      "dist",
      "build"
    ] or String.starts_with?(name, "Mnesia.")
  end

  defp file_extension_allowed?(_path, []), do: true

  defp file_extension_allowed?(path, extensions) do
    ext = Path.extname(path)

    ext in extensions or String.downcase(ext) in extensions or
      (extensions == Llm.SourceTypes.search_extensions() and Llm.SourceTypes.indexable?(path))
  end

  # Only send bytes that the scoped file reader has already approved. No
  # workspace path or model-supplied program is passed to the parser.
  @source_outline_languages ~w(python csharp javascript typescript tsx jsx rust go java c cpp ruby bash lua kotlin)

  defp validate_source_symbol_kind(kind) when kind in ["definition", "call", "import", "all"],
    do: :ok

  defp validate_source_symbol_kind(_kind) do
    {:error,
     %{
       error: "invalid_argument",
       argument: "kind",
       allowed: ["definition", "call", "import", "all"]
     }}
  end

  defp source_symbol_search(root, scope, name, kind, max_files, max_results) do
    listing = Llm.ProjectFiles.list(scope)

    source_files =
      Enum.filter(listing.files, fn entry ->
        language = Llm.SourceTypes.language(entry.relative)
        Llm.SourceTypes.code?(entry.relative) and language in @source_outline_languages
      end)

    listing_truncated? = length(source_files) > max_files
    files = Enum.take(source_files, max_files)

    needle = name |> String.split(".") |> List.last() |> String.downcase()

    {matches, scanned, parsed, parser_truncated?} =
      Enum.reduce_while(files, {[], 0, 0, false}, fn entry,
                                                     {matches, scanned, parsed, truncated?} ->
        if length(matches) >= max_results do
          {:halt, {matches, scanned, parsed, true}}
        else
          case source_outline_entry(root, entry, needle) do
            {:ok, outline} ->
              symbols =
                outline
                |> Map.get(:symbols, [])
                |> Enum.filter(&source_symbol_match?(&1, name, needle, kind))
                |> Enum.map(fn symbol ->
                  %{
                    path: Path.relative_to(entry.path, root),
                    language: Llm.SourceTypes.language(entry.relative),
                    parser: outline.parser,
                    kind: Map.get(symbol, "kind"),
                    name: Map.get(symbol, "name"),
                    qualified_name: Map.get(symbol, "qualified_name"),
                    scope: Map.get(symbol, "scope"),
                    line: Map.get(symbol, "line"),
                    end_line: Map.get(symbol, "end_line")
                  }
                end)

              next = matches ++ symbols
              rejected = Map.get(outline, :symbols_rejected, 0) > 0

              if length(next) >= max_results do
                {:halt, {Enum.take(next, max_results), scanned + 1, parsed + 1, true}}
              else
                {:cont, {next, scanned + 1, parsed + 1, truncated? or rejected}}
              end

            :skip ->
              {:cont, {matches, scanned + 1, parsed, truncated?}}
          end
        end
      end)

    %{
      root: root,
      path: Path.relative_to(scope, root),
      name: name,
      kind: kind,
      files_scanned: scanned,
      files_parsed: parsed,
      count: length(matches),
      truncated: listing_truncated? or parser_truncated?,
      symbols: matches
    }
  end

  defp source_outline_entry(root, entry, needle) do
    relative = Path.relative_to(entry.path, root)

    with {:ok, absolute} <- resolve_inside_root(root, relative),
         {:ok, stat} <- file_stat(absolute),
         :ok <- regular_file?(stat),
         true <- stat.size <= 48_000,
         {:ok, content} <- File.read(absolute),
         true <- String.valid?(content),
         true <- String.contains?(String.downcase(content), needle) do
      outline = parsed_outline(%{path: relative, content: content, start_line: 1, truncated: false})

      if Map.get(outline, :parser_available, false) do
        {:ok, outline}
      else
        :skip
      end
    else
      _ -> :skip
    end
  end

  defp source_symbol_match?(symbol, name, needle, kind) do
    symbol_kind = Map.get(symbol, "kind", "")
    symbol_name = Map.get(symbol, "name", "")
    qualified_name = Map.get(symbol, "qualified_name", "")

    kind_matches =
      case kind do
        "call" -> symbol_kind == "call"
        "import" -> symbol_kind == "import"
        "definition" -> symbol_kind not in ["call", "import"]
        "all" -> true
      end

    name_matches =
      if String.contains?(name, ".") do
        qualified_name == name
      else
        String.downcase(symbol_name) == needle
      end

    kind_matches and name_matches
  end

  defp parsed_outline(%{start_line: 1, truncated: false} = page) do
    language = Llm.SourceTypes.language(page.path)
    interpreter = System.get_env("LLM_PARSER_PYTHON", "/usr/bin/python3")
    helper = Application.app_dir(:llm, "priv/source_outline.py")

    fallback = %{
      parser: "lexical",
      parser_available: false,
      fallback_reason: "parser_unavailable_or_not_configured",
      symbols: []
    }

    if language != "elixir" and Path.type(interpreter) == :absolute and
         File.regular?(helper) and File.regular?(interpreter) do
      args = ["-I", helper, language, Integer.to_string(byte_size(page.content))]

      port =
        Port.open({:spawn_executable, String.to_charlist(interpreter)}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          {:args, Enum.map(args, &String.to_charlist/1)}
        ])

      try do
        Port.command(port, page.content)

        with {:ok, json} <- outline_output(port, ""),
             {:ok, %{"parser" => parser, "symbols" => symbols} = parsed} when is_list(symbols) <-
               Jason.decode(json) do
          limited = Enum.take(symbols, 80)

          %{
            parser: parser,
            parser_available: parser != "lexical",
            fallback_reason: parsed["fallback_reason"],
            symbols: limited,
            symbols_extracted: parsed["symbols_extracted"] || length(symbols),
            symbols_rejected:
              parsed["symbols_rejected"] || max(length(symbols) - length(limited), 0)
          }
        else
          _ -> Map.put(fallback, :fallback_reason, "parser_process_failed_or_invalid_output")
        end
      after
        if Port.info(port), do: Port.close(port)
      end
    else
      fallback
    end
  rescue
    _ ->
      %{
        parser: "lexical",
        parser_available: false,
        fallback_reason: "parser_exception",
        symbols: []
      }
  end

  defp parsed_outline(_),
    do: %{
      parser: "lexical",
      parser_available: false,
      fallback_reason: "source_not_complete",
      symbols: []
    }

  defp outline_output(port, acc) do
    receive do
      {^port, {:data, chunk}} when byte_size(acc) + byte_size(chunk) <= 65_536 ->
        outline_output(port, acc <> chunk)

      {^port, {:exit_status, 0}} ->
        {:ok, acc}

      {^port, _} ->
        :error
    after
      3000 -> :error
    end
  end

  defp declaration_candidate?(raw) when byte_size(raw) <= 240 do
    line = String.trim(raw)

    declaration =
      ~r/^(?:(?:export|default|async|pub|public|protected|private|internal|static|sealed|abstract|partial|virtual|override|inline|extern|unsafe|final)\s+)*(?:class|record|namespace|struct|interface|enum|defmodule|defp?|fn|func|function|trait|impl|type|module|object|fun|sub|CREATE\s+(?:TABLE|VIEW|FUNCTION))\b/i

    method = ~r/^(?:[A-Za-z_][\w.:<>?,\[\]*&]*\s+){1,8}[A-Za-z_][\w:]*\s*\(/

    not Regex.match?(
      ~r/^(?:return|throw|new|if|for|while|using|await)\b|password|api[_-]?key|bearer\s|secret|token\s*[:=]/i,
      line
    ) and
      (Regex.match?(declaration, line) or Regex.match?(method, line))
  end

  defp declaration_candidate?(_), do: false

  defp search_extensions([]), do: Llm.SourceTypes.search_extensions()
  defp search_extensions(extensions), do: extensions

  defp search_text(
         root,
         path,
         %File.Stat{type: :regular},
         query,
         _recursive?,
         case_sensitive?,
         extensions,
         max_results
       ) do
    if file_extension_allowed?(path, extensions) do
      search_files(root, [path], query, case_sensitive?, max_results)
    else
      {:ok, [], false}
    end
  end

  defp search_text(
         root,
         path,
         %File.Stat{type: :directory},
         query,
         recursive?,
         case_sensitive?,
         extensions,
         max_results
       ) do
    with {:ok, files, files_truncated?} <-
           list_files(root, path, recursive?, extensions, 5_000) do
      file_paths =
        Enum.map(files, fn %{path: relative_path} ->
          Path.join(root, relative_path)
        end)

      {:ok, matches, results_truncated?} =
        search_files(root, file_paths, query, case_sensitive?, max_results)

      {:ok, matches, files_truncated? or results_truncated?}
    end
  end

  defp search_text(
         _root,
         _path,
         %File.Stat{type: type},
         _query,
         _recursive?,
         _case_sensitive?,
         _extensions,
         _max_results
       ) do
    {:error,
     %{
       error: "not_searchable",
       type: inspect(type)
     }}
  end

  defp search_files(root, file_paths, query, case_sensitive?, max_results) do
    normalized_query = normalize_search_text(query, case_sensitive?)

    {matches, truncated?} =
      Enum.reduce_while(file_paths, {[], false}, fn file_path, {matches, _truncated?} ->
        remaining = max_results - length(matches)

        cond do
          remaining <= 0 ->
            {:halt, {matches, true}}

          true ->
            case search_file(root, file_path, normalized_query, case_sensitive?, remaining) do
              {:ok, file_matches, file_truncated?} ->
                next_matches = matches ++ file_matches

                if file_truncated? or length(next_matches) >= max_results do
                  {:halt, {next_matches, true}}
                else
                  {:cont, {next_matches, false}}
                end

              {:skip, _reason} ->
                {:cont, {matches, false}}

              {:error, _error} ->
                {:cont, {matches, false}}
            end
        end
      end)

    {:ok, matches, truncated?}
  end

  defp search_file(root, file_path, normalized_query, case_sensitive?, remaining) do
    with {:ok, stat} <- File.lstat(file_path),
         true <- stat.type == :regular,
         true <- stat.size <= 500_000,
         {:ok, content} <- File.read(file_path),
         true <- String.valid?(content) do
      lines =
        content
        |> String.split("\n")
        |> Enum.with_index(1)

      {matches, truncated?} =
        Enum.reduce_while(lines, {[], false}, fn {line, line_number}, {matches, _truncated?} ->
          normalized_line = normalize_search_text(line, case_sensitive?)

          if String.contains?(normalized_line, normalized_query) do
            match = %{
              path: Path.relative_to(file_path, root),
              line: line_number,
              preview: preview_line(line)
            }

            next_matches = matches ++ [match]

            if length(next_matches) >= remaining do
              {:halt, {next_matches, true}}
            else
              {:cont, {next_matches, false}}
            end
          else
            {:cont, {matches, false}}
          end
        end)

      {:ok, matches, truncated?}
    else
      false -> {:skip, :not_text_or_too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_search_text(text, true), do: text
  defp normalize_search_text(text, false), do: String.downcase(text)

  defp preview_line(line) do
    line
    |> String.trim()
    |> String.slice(0, 240)
  end

  defp ensure_git_repo(root) do
    git_dir = Path.join(root, ".git")

    if File.dir?(git_dir) or File.regular?(git_dir) do
      :ok
    else
      {:error, %{error: "not_a_git_repo", root: root}}
    end
  end

  defp run_git(root, args) do
    case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output, 0}
      {output, status} -> {:ok, output, status}
    end
  rescue
    error -> {:error, %{error: "git_command_failed", reason: inspect(error)}}
  end

  defp maybe_resolve_path(_root, nil), do: {:ok, nil}
  defp maybe_resolve_path(root, path), do: resolve_inside_root(root, path)

  defp path_args(nil), do: []
  defp path_args(path), do: ["--", path]

  defp truncate_git_output(output) do
    max_chars = 20_000

    if String.length(output) > max_chars do
      String.slice(output, 0, max_chars) <>
        "\n\n[Git output truncated. #{String.length(output) - max_chars} characters omitted.]"
    else
      output
    end
  end

  # Git text output is paged exactly like `editor_read_file`: whole lines from
  # `start_line`, bounded by bytes, plus `next_line` to resume. The old
  # behaviour sliced the output and said how much was dropped, which told the
  # model what it was missing but gave it no way to ask for it.
  defp page_git_output(output, start_line) do
    lines = split_keeping_newlines(output)
    total = length(lines)
    {taken, bytes} = take_within_bytes(Enum.drop(lines, start_line - 1), @git_page_max_bytes)
    count = length(taken)
    end_line = start_line + count - 1
    truncated? = start_line - 1 + count < total

    %{
      content: IO.iodata_to_binary(taken),
      start_line: start_line,
      end_line: end_line,
      next_line: if(truncated?, do: end_line + 1),
      total_lines: total,
      returned_bytes: bytes,
      truncated: truncated?
    }
  end

  defp split_keeping_newlines(""), do: []

  defp split_keeping_newlines(text) do
    {body, [last]} = text |> String.split("\n") |> Enum.split(-1)
    terminated = Enum.map(body, &(&1 <> "\n"))

    if last == "", do: terminated, else: terminated ++ [last]
  end

  # Always takes at least one line, so a single line longer than the budget
  # still makes progress instead of returning an empty page forever.
  defp take_within_bytes(lines, max_bytes), do: take_within_bytes(lines, max_bytes, [], 0)

  defp take_within_bytes([], _max_bytes, taken, bytes), do: {Enum.reverse(taken), bytes}

  defp take_within_bytes([line | rest], max_bytes, taken, bytes) do
    size = byte_size(line)

    cond do
      taken == [] -> take_within_bytes(rest, max_bytes, [line], size)
      bytes + size > max_bytes -> {Enum.reverse(taken), bytes}
      true -> take_within_bytes(rest, max_bytes, [line | taken], bytes + size)
    end
  end

  @doc false
  @spec parse_git_log(String.t()) :: [%{hash: String.t(), date: String.t(), message: String.t()}]
  def parse_git_log(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      case String.split(line, "\t", parts: 3) do
        [hash, date, message] -> %{hash: hash, date: date, message: message}
        [hash, date] -> %{hash: hash, date: date, message: ""}
        [hash] -> %{hash: hash, date: "", message: ""}
      end
    end)
  end

  defp validate_line_range(start_line, end_line)
       when is_integer(start_line) and is_integer(end_line) and start_line > 0 and
              end_line >= start_line do
    :ok
  end

  defp validate_line_range(_start_line, _end_line) do
    {:error, %{error: "invalid_line_range", message: "start_line must be > 0 and <= end_line"}}
  end

  defp optional_integer(args, key, default) do
    value = Map.get(args, key) || Map.get(args, String.to_atom(key))

    case value do
      nil ->
        {:ok, default}

      value when is_integer(value) and value > 0 ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} when parsed > 0 -> {:ok, parsed}
          _ -> {:ok, default}
        end

      _ ->
        {:ok, default}
    end
  end

  defp build_test_args(_root, nil, nil) do
    {:ok, []}
  end

  defp build_test_args(root, path, nil) do
    with {:ok, absolute_path} <- resolve_inside_root(root, path),
         true <-
           String.ends_with?(absolute_path, "_test.exs") or
             String.ends_with?(absolute_path, "_test.eex") or
             {:error, %{error: "not_a_test_file", path: path}} do
      {:ok, [absolute_path]}
    end
  end

  defp build_test_args(root, path, line) when is_integer(line) and line > 0 do
    with {:ok, absolute_path} <- resolve_inside_root(root, path) do
      {:ok, ["#{absolute_path}:#{line}"]}
    end
  end

  defp build_test_args(_root, _path, _line) do
    {:error, %{error: "invalid_test_args", message: "line must be a positive integer"}}
  end

  defp build_compile_args(true), do: ["--warnings-as-errors"]
  defp build_compile_args(false), do: []

  defp run_mix_task(root, task_name, extra_args, timeout_ms) do
    task =
      Task.async(fn ->
        System.cmd("mix", [task_name | extra_args], cd: root, stderr_to_stdout: true)
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, exit_status}} ->
        {:ok, output, exit_status, false}

      nil ->
        {:ok, "mix #{task_name} timed out after #{timeout_ms}ms. The process was killed.", -1,
         true}

      {:exit, reason} ->
        {:error, %{error: "task_crashed", task: task_name, reason: inspect(reason)}}
    end
  rescue
    error ->
      {:error, %{error: "mix_command_failed", task: task_name, reason: Exception.message(error)}}
  end

  defp allowed_mix_task(task) do
    cond do
      task in @mix_task_allowlist ->
        :ok

      Enum.any?(@mix_task_prefixes, &String.starts_with?(task, &1)) ->
        :ok

      true ->
        {:error,
         %{
           error: "mix_task_not_allowed",
           task: task,
           allowed: Enum.sort(@mix_task_allowlist)
         }}
    end
  end

  # cd: root keeps the task in the workspace, but an argument can still name a
  # path out of it (`mix new ../../elsewhere`). Mix tasks take paths in too many
  # shapes to resolve them one by one, so the escape itself is refused.
  defp mix_task_args(args) do
    case Map.get(args, "args") || Map.get(args, :args) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1) do
          case Enum.find(list, &escaping_argument?/1) do
            nil -> {:ok, list}
            bad -> {:error, %{error: "argument_escapes_workspace", argument: bad}}
          end
        else
          {:error, %{error: "invalid_arguments", reason: "every argument must be a string"}}
        end

      other ->
        {:error, %{error: "invalid_arguments", reason: "expected a list, got #{inspect(other)}"}}
    end
  end

  defp escaping_argument?(argument) do
    String.starts_with?(argument, "/") or
      argument == ".." or
      String.contains?(argument, "../") or
      String.ends_with?(argument, "/..")
  end

  # The root itself and the git directory are never the agent's to remove: one
  # deletes the workspace, the other deletes the only record of what it changed.
  defp deletable?(absolute_root, absolute_path) do
    git_dir = Path.join(absolute_root, ".git")

    cond do
      absolute_path == absolute_root ->
        {:error, %{error: "refused", reason: "the workspace root cannot be deleted"}}

      absolute_path == git_dir or String.starts_with?(absolute_path, git_dir <> "/") ->
        {:error, %{error: "refused", reason: "the .git directory cannot be modified"}}

      true ->
        :ok
    end
  end

  defp movable_destination(absolute_to, overwrite?) do
    if not overwrite? and File.exists?(absolute_to) do
      {:error,
       %{
         error: "destination_exists",
         reason: "pass overwrite: true to replace it"
       }}
    else
      :ok
    end
  end

  defp delete_path(absolute_root, absolute_path, recursive?) do
    relative = Path.relative_to(absolute_path, absolute_root)

    cond do
      not File.exists?(absolute_path) ->
        {:error, %{error: "not_found", path: relative}}

      File.dir?(absolute_path) and not recursive? ->
        case File.rmdir(absolute_path) do
          :ok ->
            {:ok, %{path: relative, deleted: :directory}}

          {:error, _reason} ->
            {:error,
             %{
               error: "directory_not_empty",
               path: relative,
               reason: "pass recursive: true to delete it and everything in it"
             }}
        end

      File.dir?(absolute_path) ->
        case File.rm_rf(absolute_path) do
          {:ok, removed} ->
            {:ok, %{path: relative, deleted: :directory, entries_removed: length(removed)}}

          {:error, reason, at} ->
            {:error, %{error: "delete_failed", reason: inspect(reason), at: at}}
        end

      true ->
        case File.rm(absolute_path) do
          :ok -> {:ok, %{path: relative, deleted: :file}}
          {:error, reason} -> {:error, %{error: "delete_failed", reason: inspect(reason)}}
        end
    end
  end

  defp truncate_task_output(output) do
    max_chars = 30_000

    if String.length(output) > max_chars do
      String.slice(output, 0, max_chars) <>
        "\n\n[Output truncated. #{String.length(output) - max_chars} characters omitted.]"
    else
      output
    end
  end

  defp patch_file(args) do
    with {:ok, root} <- required_string(args, "root"),
         {:ok, path} <- required_string(args, "path"),
         {:ok, search} <- required_string(args, "search"),
         {:ok, replace} <- required_string(args, "replace"),
         {:ok, all?} <- optional_boolean(args, "all", false),
         {:ok, absolute_root} <- workspace_root(root),
         {:ok, absolute_path} <- resolve_inside_root(absolute_root, path),
         {:ok, stat} <- file_stat(absolute_path),
         :ok <- regular_file?(stat),
         {:ok, original} <- File.read(absolute_path) do
      cond do
        String.contains?(original, search) ->
          patched = apply_patch(original, search, replace, all?)

          case File.write(absolute_path, patched) do
            :ok ->
              {:ok,
               %{
                 path: Path.relative_to(absolute_path, absolute_root),
                 bytes_written: byte_size(patched),
                 occurrences_replaced: count_replacements(original, search, all?),
                 patched_content: truncate_patch_preview(patched)
               }}

            {:error, reason} ->
              {:error, %{error: "file_write_failed", reason: inspect(reason)}}
          end

        true ->
          # Try whitespace-normalized search as fallback
          case find_normalized_match(original, search) do
            {:ok, normalized_search} ->
              patched = apply_patch(original, normalized_search, replace, all?)

              case File.write(absolute_path, patched) do
                :ok ->
                  {:ok,
                   %{
                     path: Path.relative_to(absolute_path, absolute_root),
                     bytes_written: byte_size(patched),
                     occurrences_replaced: count_replacements(original, normalized_search, all?),
                     note: "Search text was matched using whitespace normalization.",
                     patched_content: truncate_patch_preview(patched)
                   }}

                {:error, reason} ->
                  {:error, %{error: "file_write_failed", reason: inspect(reason)}}
              end

            :error ->
              {:error,
               %{
                 error: "search_text_not_found",
                 message:
                   "The search text was not found in the file. Make sure it matches exactly, including whitespace and indentation.",
                 search_preview: String.slice(search, 0, 200)
               }}
          end
      end
    end
  end

  # Private helpers for patching

  defp apply_patch(original, search, replace, true) do
    String.replace(original, search, replace)
  end

  defp apply_patch(original, search, replace, false) do
    # Replace only first occurrence
    case :binary.match(original, search) do
      {pos, len} ->
        <<before::binary-size(^pos), _::binary-size(^len), rest::binary>> = original
        before <> replace <> rest

      :nomatch ->
        original
    end
  end

  defp count_replacements(original, search, true) do
    original
    |> String.split(search)
    |> length()
    |> Kernel.-(1)
    |> max(0)
  end

  defp count_replacements(original, search, false) do
    case :binary.match(original, search) do
      {_pos, _len} -> 1
      :nomatch -> 0
    end
  end

  defp truncate_patch_preview(content) do
    max_chars = 5_000

    if String.length(content) > max_chars do
      String.slice(content, 0, max_chars) <>
        "\n\n[Preview truncated. Full file written successfully.]"
    else
      content
    end
  end

  defp find_normalized_match(original, search) do
    # Normalize whitespace in both for comparison
    normalize = fn s ->
      s
      |> String.replace(~r/\r\n/, "\n")
      |> String.trim()
    end

    normalized_search = normalize.(search)

    # Try to find a substring of original that matches when normalized
    original
    |> String.split("\n")
    |> Enum.chunk_every(String.split(search, "\n") |> length(), 1, :discard)
    |> Enum.find_value(fn chunk ->
      candidate = Enum.join(chunk, "\n")

      if normalize.(candidate) == normalized_search do
        {:ok, candidate}
      else
        nil
      end
    end)
    |> case do
      {:ok, _} = match -> match
      nil -> :error
    end
  end

  defp validate_diff_mode(mode) when mode in ["unstaged", "staged", "all", "commit", "between"],
    do: :ok

  defp validate_diff_mode(_mode),
    do:
      {:error,
       %{
         error: "invalid_diff_mode",
         valid_modes: ["unstaged", "staged", "all", "commit", "between"]
       }}

  defp validate_diff_refs("commit", nil, _ref2),
    do: {:error, %{error: "missing_ref", message: "commit mode requires 'ref' parameter"}}

  defp validate_diff_refs("between", nil, _ref2),
    do: {:error, %{error: "missing_ref", message: "between mode requires 'ref' parameter"}}

  defp validate_diff_refs("between", _ref, nil),
    do: {:error, %{error: "missing_ref2", message: "between mode requires 'ref2' parameter"}}

  defp validate_diff_refs(_mode, _ref, _ref2), do: :ok

  defp build_diff_args("unstaged", nil, nil, absolute_path) do
    {:ok, ["diff"] ++ path_args(absolute_path)}
  end

  defp build_diff_args("staged", nil, nil, absolute_path) do
    {:ok, ["diff", "--cached"] ++ path_args(absolute_path)}
  end

  defp build_diff_args("all", nil, nil, absolute_path) do
    {:ok, ["diff", "HEAD"] ++ path_args(absolute_path)}
  end

  defp build_diff_args("commit", ref, nil, absolute_path) do
    {:ok, ["show", ref] ++ path_args(absolute_path)}
  end

  defp build_diff_args("between", ref, ref2, absolute_path) do
    {:ok, ["diff", ref, ref2] ++ path_args(absolute_path)}
  end

  defp build_diff_args(_mode, _ref, _ref2, _absolute_path) do
    {:error, %{error: "invalid_diff_args"}}
  end
end
