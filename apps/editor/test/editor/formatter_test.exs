defmodule Editor.FormatterTest do
  use ExUnit.Case, async: false

  setup do
    assert is_pid(Process.whereis(Editor.Formatter.TaskSupervisor))
    assert is_pid(Process.whereis(Editor.Formatter))

    root = Path.join(System.tmp_dir!(), "editor_formatter_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "mix.exs"), "defmodule Fake.MixProject do end\n")

    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root}
  end

  @tag formatter: true
  test "formats a saved elixir file and returns disk content", %{root: root} do
    path = Path.join(root, "ugly.ex")
    File.write!(path, "defmodule  Ugly do   def f(x) do x+1  end  end\n")

    assert {:ok, formatted} = Editor.Formatter.format(path)
    assert {:ok, formatted} == File.read(path)
    assert formatted =~ "defmodule Ugly do"
  end

  @tag formatter: true
  test "returns the syntax error instead of touching the file", %{root: root} do
    path = Path.join(root, "broken.ex")
    File.write!(path, "defmodule Broken do\n  def f( do\nend\n")

    assert {:error, message} = Editor.Formatter.format(path)
    assert message != ""
    assert {:ok, unchanged} = File.read(path)
    assert unchanged =~ "def f( do"
  end

  test "skips extensions mix format does not handle", %{root: root} do
    path = Path.join(root, "notes.txt")
    File.write!(path, "not   elixir\n")

    assert {:ok, :skipped} = Editor.Formatter.format(path)
    assert File.read!(path) == "not   elixir\n"
  end

  test "formattable? covers the extensions the editor opens" do
    assert Editor.Formatter.formattable?("lib/foo.ex")
    assert Editor.Formatter.formattable?("templates/x.heex")
    refute Editor.Formatter.formattable?("assets/app.js")
    refute Editor.Formatter.formattable?(nil)
  end
end
