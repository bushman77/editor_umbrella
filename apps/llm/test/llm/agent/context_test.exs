defmodule Llm.Agent.ContextTest do
  use ExUnit.Case, async: true

  alias Llm.Agent.Context

  setup do
    root = Path.join(System.tmp_dir!(), "llm_agent_ctx_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "# project\n")
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  defp write!(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  test "resolves the project root from a subdirectory", %{root: root} do
    nested = Path.join([root, "apps", "core"])
    File.mkdir_p!(nested)

    assert {:ok, request} = Context.build("why", workspace: nested, related: false)
    assert request.workspace_root == root
  end

  test "falls back to the workspace when nothing above it is a project" do
    plain = Path.join(System.tmp_dir!(), "llm_agent_plain_#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf(plain) end)

    assert {:ok, request} = Context.build("why", workspace: plain, related: false)
    assert request.workspace_root == plain
  end

  test "the first --file becomes the selected file and an open buffer", %{root: root} do
    a = write!(root, "lib/a.ex", "defmodule A do\nend\n")
    b = write!(root, "lib/b.ex", "defmodule B do\nend\n")

    assert {:ok, request} = Context.build("why", workspace: root, files: [a, b], related: false)

    assert request.selected_file == a
    assert [buffer_a, buffer_b] = request.open_buffers
    assert buffer_a.path == a
    assert buffer_a.content == "defmodule A do\nend\n"
    assert buffer_a.byte_size == byte_size(buffer_a.content)
    assert buffer_a.in_focus?
    refute buffer_b.in_focus?
  end

  test "an explicit selected file wins over the file order", %{root: root} do
    a = write!(root, "lib/a.ex", "defmodule A do\nend\n")
    b = write!(root, "lib/b.ex", "defmodule B do\nend\n")

    assert {:ok, request} =
             Context.build("why",
               workspace: root,
               files: [a, b],
               selected_file: b,
               related: false
             )

    assert request.selected_file == b
    assert Enum.find(request.open_buffers, & &1.in_focus?).path == b
  end

  test "fills git status when the workspace is a repository", %{root: root} do
    {_out, 0} = System.cmd("git", ["init", "--initial-branch", "trunk"], cd: root)
    {_out, 0} = System.cmd("git", ["config", "user.email", "t@example.com"], cd: root)
    {_out, 0} = System.cmd("git", ["config", "user.name", "T"], cd: root)
    {_out, 0} = System.cmd("git", ["add", "."], cd: root)
    {_out, 0} = System.cmd("git", ["commit", "-m", "first"], cd: root)

    assert {:ok, request} = Context.build("why", workspace: root, related: false)
    assert request.git_status.branch == "trunk"
  end

  test "leaves git status nil outside a repository", %{root: root} do
    assert {:ok, request} = Context.build("why", workspace: root, related: false)
    assert request.git_status == nil
  end

  test "passes policy and token options straight through", %{root: root} do
    assert {:ok, request} =
             Context.build("why",
               workspace: root,
               related: false,
               policy: :read_only,
               max_tokens: 2_048,
               max_rounds: 3
             )

    assert request.policy == :read_only
    assert request.max_tokens == 2_048
    assert request.max_rounds == 3
  end

  test "defaults to the trusted policy", %{root: root} do
    assert {:ok, request} = Context.build("why", workspace: root, related: false)
    assert request.policy == :trusted
  end

  test "related context is empty with no selected file", %{root: root} do
    assert {:ok, request} = Context.build("why", workspace: root)
    assert request.related_context == ""
    assert request.related_files == []
  end

  test "rejects a workspace that is not a directory" do
    missing = Path.join(System.tmp_dir!(), "llm_agent_missing_#{System.unique_integer()}")

    assert {:error, {:not_a_directory, ^missing}} = Context.build("why", workspace: missing)
  end

  test "rejects a file that cannot be read", %{root: root} do
    missing = Path.join(root, "lib/nope.ex")

    assert {:error, {:not_a_file, ^missing}} =
             Context.build("why", workspace: root, files: [missing])
  end
end
