defmodule Llm.ToolRouterFilesystemTest do
  @moduledoc """
  The mutating filesystem tools and `mix_run`'s guards.

  Setup mirrors `Llm.ToolRouterWorkspaceSecurityTest`: a trusted root named by
  LLM_TOOL_WORKSPACE_ROOT, a project inside it, and a sibling outside it.
  """
  use ExUnit.Case, async: false

  alias Llm.ToolRouter

  setup do
    suffix = System.unique_integer([:positive, :monotonic])
    base = Path.join(System.tmp_dir!(), "llm-tool-fs-#{suffix}")
    trusted = Path.join(base, "trusted")
    project = Path.join(trusted, "project")
    outside = Path.join(base, "outside")

    File.mkdir_p!(project)
    File.mkdir_p!(outside)
    File.write!(Path.join(project, "keep.txt"), "keep\n")
    File.write!(Path.join(outside, "secret.txt"), "secret\n")

    previous_root = System.get_env("LLM_TOOL_WORKSPACE_ROOT")
    System.put_env("LLM_TOOL_WORKSPACE_ROOT", trusted)

    on_exit(fn ->
      if previous_root do
        System.put_env("LLM_TOOL_WORKSPACE_ROOT", previous_root)
      else
        System.delete_env("LLM_TOOL_WORKSPACE_ROOT")
      end

      File.rm_rf!(base)
    end)

    %{project: project, trusted: trusted, outside: outside}
  end

  describe "editor_delete_path" do
    test "deletes a file", %{project: project} do
      File.write!(Path.join(project, "gone.txt"), "x")

      assert {:ok, %{deleted: :file, path: "gone.txt"}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => "gone.txt"})

      refute File.exists?(Path.join(project, "gone.txt"))
    end

    test "deletes an empty directory but refuses a full one without recursive", %{
      project: project
    } do
      File.mkdir_p!(Path.join(project, "empty"))
      File.mkdir_p!(Path.join(project, "full"))
      File.write!(Path.join(project, "full/a.txt"), "a")

      assert {:ok, %{deleted: :directory}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => "empty"})

      assert {:error, %{error: "directory_not_empty"}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => "full"})

      assert File.exists?(Path.join(project, "full/a.txt"))
    end

    test "deletes a full directory when asked to", %{project: project} do
      File.mkdir_p!(Path.join(project, "tree/deep"))
      File.write!(Path.join(project, "tree/deep/a.txt"), "a")

      assert {:ok, %{deleted: :directory, entries_removed: removed}} =
               ToolRouter.call("editor_delete_path", %{
                 "root" => project,
                 "path" => "tree",
                 "recursive" => true
               })

      assert removed >= 3
      refute File.exists?(Path.join(project, "tree"))
    end

    test "refuses the workspace root itself", %{project: project} do
      assert {:error, %{error: "refused", reason: reason}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => "."})

      assert reason =~ "root"
      assert File.exists?(project)
    end

    test "refuses the git directory and anything in it", %{project: project} do
      File.mkdir_p!(Path.join(project, ".git/objects"))
      File.write!(Path.join(project, ".git/HEAD"), "ref: refs/heads/main\n")

      assert {:error, %{error: "refused"}} =
               ToolRouter.call("editor_delete_path", %{
                 "root" => project,
                 "path" => ".git",
                 "recursive" => true
               })

      assert {:error, %{error: "refused"}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => ".git/HEAD"})

      assert File.exists?(Path.join(project, ".git/HEAD"))
    end

    test "refuses a path outside the root", %{project: project, outside: outside} do
      assert {:error, _} =
               ToolRouter.call("editor_delete_path", %{
                 "root" => project,
                 "path" => "../../outside/secret.txt"
               })

      assert File.exists?(Path.join(outside, "secret.txt"))
    end

    test "reports a missing path rather than succeeding", %{project: project} do
      assert {:error, %{error: "not_found"}} =
               ToolRouter.call("editor_delete_path", %{"root" => project, "path" => "nope.txt"})
    end
  end

  describe "editor_move_path" do
    test "renames a file and creates missing parents", %{project: project} do
      assert {:ok, %{from: "keep.txt", to: "lib/moved.txt"}} =
               ToolRouter.call("editor_move_path", %{
                 "root" => project,
                 "from" => "keep.txt",
                 "to" => "lib/moved.txt"
               })

      assert File.read!(Path.join(project, "lib/moved.txt")) == "keep\n"
      refute File.exists?(Path.join(project, "keep.txt"))
    end

    test "refuses to clobber a destination unless told to", %{project: project} do
      File.write!(Path.join(project, "taken.txt"), "original\n")

      assert {:error, %{error: "destination_exists"}} =
               ToolRouter.call("editor_move_path", %{
                 "root" => project,
                 "from" => "keep.txt",
                 "to" => "taken.txt"
               })

      assert File.read!(Path.join(project, "taken.txt")) == "original\n"

      assert {:ok, _} =
               ToolRouter.call("editor_move_path", %{
                 "root" => project,
                 "from" => "keep.txt",
                 "to" => "taken.txt",
                 "overwrite" => true
               })

      assert File.read!(Path.join(project, "taken.txt")) == "keep\n"
    end

    test "clamps the destination, not only the source", %{project: project, outside: outside} do
      assert {:error, _} =
               ToolRouter.call("editor_move_path", %{
                 "root" => project,
                 "from" => "keep.txt",
                 "to" => "../../outside/stolen.txt"
               })

      refute File.exists?(Path.join(outside, "stolen.txt"))
      assert File.exists?(Path.join(project, "keep.txt"))
    end

    test "refuses to move the git directory", %{project: project} do
      File.mkdir_p!(Path.join(project, ".git"))

      assert {:error, %{error: "refused"}} =
               ToolRouter.call("editor_move_path", %{
                 "root" => project,
                 "from" => ".git",
                 "to" => "git-backup"
               })

      assert File.dir?(Path.join(project, ".git"))
    end
  end

  describe "editor_create_directory" do
    test "creates nested directories and is safe to repeat", %{project: project} do
      args = %{"root" => project, "path" => "apps/new_app/lib"}

      assert {:ok, %{path: "apps/new_app/lib"}} =
               ToolRouter.call("editor_create_directory", args)

      assert File.dir?(Path.join(project, "apps/new_app/lib"))
      assert {:ok, _} = ToolRouter.call("editor_create_directory", args)
    end

    test "refuses a directory outside the root", %{project: project, outside: outside} do
      assert {:error, _} =
               ToolRouter.call("editor_create_directory", %{
                 "root" => project,
                 "path" => "../../outside/new"
               })

      refute File.exists?(Path.join(outside, "new"))
    end
  end

  describe "fit_schemas/2" do
    test "a roomy window keeps the schemas as written" do
      tools = ToolRouter.tools()
      budget = Llm.Budget.context_budget(context_size: 49_152, max_tokens: 16_384)

      assert ToolRouter.fit_schemas(tools, budget) == tools
    end

    test "a tight window sheds detail rather than tools" do
      tools = ToolRouter.tools()
      budget = Llm.Budget.context_budget(context_size: 8_192, max_tokens: 2_048)

      fitted = ToolRouter.fit_schemas(tools, budget)

      assert length(fitted) == length(tools), "tools are never dropped, only their detail"
      assert Llm.Budget.tools_tokens(fitted) < Llm.Budget.tools_tokens(tools)
      assert budget - Llm.Budget.tools_tokens(fitted) > div(budget, 3)
    end

    test "a roomier window keeps at least as much as a tighter one" do
      tools = ToolRouter.tools()

      sizes =
        for {ctx, out} <- [{8_192, 2_048}, {16_384, 3_072}, {49_152, 16_384}] do
          budget = Llm.Budget.context_budget(context_size: ctx, max_tokens: out)
          Llm.Budget.tools_tokens(ToolRouter.fit_schemas(tools, budget))
        end

      assert sizes == Enum.sort(sizes),
             "expected non-decreasing detail with window size, got #{inspect(sizes)}"
    end

    test "every tool still says what it is for at the smallest level" do
      for tool <- ToolRouter.compact_schemas(ToolRouter.tools()) do
        description = get_in(tool, [:function, :description])

        assert is_binary(description) and String.length(description) > 20,
               "#{get_in(tool, [:function, :name])} loses its purpose when compacted"
      end
    end

    test "mix_run keeps the scaffolding instruction at every level" do
      # The reason this is pinned: the instruction lived in sentence two, and
      # every profile that compacts cut it, so the model never learned that
      # `new` scaffolds an umbrella child.
      for budget <- [5_888, 12_985, 31_785] do
        mix_run =
          ToolRouter.tools()
          |> ToolRouter.fit_schemas(budget)
          |> Enum.find(&(get_in(&1, [:function, :name]) == "mix_run"))

        description = get_in(mix_run, [:function, :description])

        assert description =~ "new", "budget #{budget} lost the scaffolding instruction"
        assert description =~ "umbrella", "budget #{budget} lost the umbrella guidance"
      end
    end
  end

  describe "mix_run guards" do
    test "refuses a task that is not on the allowlist", %{project: project} do
      for task <- ["cmd", "run", "do", "hex.publish", "archive.install"] do
        assert {:error, %{error: "mix_task_not_allowed", task: ^task}} =
                 ToolRouter.call("mix_run", %{"root" => project, "task" => task})
      end
    end

    test "allows generators by prefix", %{project: project} do
      refute match?(
               {:error, %{error: "mix_task_not_allowed"}},
               ToolRouter.call("mix_run", %{
                 "root" => project,
                 "task" => "phx.gen.notifier",
                 "args" => ["--help"]
               })
             )
    end

    test "refuses arguments that point outside the workspace", %{project: project} do
      for bad <- ["../elsewhere", "/etc/passwd", "apps/../../x", ".."] do
        assert {:error, %{error: "argument_escapes_workspace", argument: ^bad}} =
                 ToolRouter.call("mix_run", %{
                   "root" => project,
                   "task" => "new",
                   "args" => [bad]
                 })
      end
    end

    test "accepts ordinary generator arguments", %{project: project} do
      assert {:error, %{error: "mix_task_not_allowed"}} =
               ToolRouter.call("mix_run", %{
                 "root" => project,
                 "task" => "definitely_not_a_task",
                 "args" => ["apps/my_app", "--sup"]
               })
    end

    test "rejects arguments that are not a list of strings", %{project: project} do
      assert {:error, %{error: "invalid_arguments"}} =
               ToolRouter.call("mix_run", %{
                 "root" => project,
                 "task" => "format",
                 "args" => "apps/my_app"
               })

      assert {:error, %{error: "invalid_arguments"}} =
               ToolRouter.call("mix_run", %{
                 "root" => project,
                 "task" => "format",
                 "args" => ["ok", 42]
               })
    end
  end
end
