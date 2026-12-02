defmodule Editor.ProjectIndex.BackgroundIndexTest do
  # Shared sandbox: the run happens in a supervised task, not this process.
  use Editor.DataCase, async: false

  alias Editor.ProjectIndex

  @tag :tmp_dir
  test "runs under the supervisor, reports progress and allows one run per root", %{
    tmp_dir: root
  } do
    for i <- 1..30 do
      path = Path.join(root, "lib/m#{i}.ex")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "defmodule Bg.M#{i} do\n  def f, do: #{i}\nend\n")
    end

    Phoenix.PubSub.subscribe(Editor.PubSub, ProjectIndex.topic(root))

    assert {:ok, pid} = ProjectIndex.start_index(root)
    ref = Process.monitor(pid)

    assert_receive {:project_index_progress, %{phase: :analyzing, total: 30}}, 5_000
    assert_receive {:project_index_progress, %{phase: :done, done: 30, failed: 0}}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000

    refute ProjectIndex.running?(root)
    assert {:ok, %{status: "ready", indexed_files: 30}} = ProjectIndex.status(root)
  end

  test "a run that is already going is not started twice" do
    root = System.tmp_dir!()
    {:ok, _owner} = Registry.register(Editor.ProjectIndex.Registry, Path.expand(root), nil)

    assert ProjectIndex.running?(root)
    assert {:error, :already_running} = ProjectIndex.start_index(root)
  end
end
