defmodule Llm.PreflightTest do
  use ExUnit.Case, async: true
  alias Llm.{Investigation, Preflight}
  alias SymbrellaCore.Evidence

  @tools ~w(editor_find_symbol editor_read_file editor_list_files editor_search_workspace)

  @tag :tmp_dir
  test "mixed-language search, inventory and outline respect workspace boundaries", %{
    tmp_dir: root
  } do
    for {path, source} <- [
          {"PreviewMeshExporter.cs", "public static class PreviewMeshExporter {}"},
          {"Unreal.csproj", "<Project />"},
          {"scene.py", "def load_scene(): pass"},
          {"main.rs", "fn main() {}"},
          {"mesh.vert", "void main() {}"},
          {"Dockerfile", "FROM scratch"}
        ] do
      File.write!(Path.join(root, path), source)
    end

    assert Llm.SourceTypes.language("Tools.CS") == "csharp"
    refute Llm.SourceTypes.code?("scene.glb")
    names = Llm.ToolRouter.tools() |> Investigation.read_tools() |> Enum.map(& &1.function.name)
    assert "editor_source_outline" in names
    assert "editor_workspace_languages" in names
    refute "editor_write_file" in names

    Llm.ToolRouter.with_workspace_root(root, fn ->
      call = fn name, args -> Llm.ToolRouter.call(name, Map.put(args, "root", root)) end
      assert {:ok, inventory} = call.("editor_workspace_languages", %{})
      assert "Unreal.csproj" in inventory.manifests
      assert "Dockerfile" in inventory.manifests
      for lang <- ~w(csharp python rust glsl), do: assert(inventory.languages[lang] == 1)

      assert {:ok, %{matches: [%{line: 1}]}} =
               call.("editor_search_workspace", %{"query" => "PreviewMeshExporter"})

      assert {:ok, %{candidates: [%{line: 1}], language: "csharp"}} =
               call.("editor_source_outline", %{"path" => "PreviewMeshExporter.cs"})

      assert {:error, %{error: "path_outside_workspace"}} =
               call.("editor_source_outline", %{"path" => "../outside.cs"})
    end)
  end

  test "explicit C# reads contribute source lines without Elixir index queries" do
    path = "tools/unreal/PreviewMeshExporter.cs"
    text = "public static class PreviewMeshExporter {}\n"

    result =
      Preflight.run(state(), "Inspect #{path}", @tools, fn
        "editor_read_file", %{"path" => ^path} ->
          {:ok,
           %{
             path: path,
             content: text,
             start_line: 1,
             byte_size: byte_size(text),
             truncated: false
           }}

        name, _ ->
          send(self(), {:unexpected, name})
      end)

    refute_received {:unexpected, _}
    assert result.discovery.queries == 0
    assert [path, 1, String.trim(text)] in result.preflight
    assert result.checked == %{}
  end

  @tag :tmp_dir
  test "retrieves a buried C# exception with the complete relevant method before inference", %{
    tmp_dir: root
  } do
    fixture = Path.expand("fixtures/symbrella_v9/PreviewMeshExporter.cs", __DIR__)
    path = "PreviewMeshExporter.cs"
    destination = Path.join(root, path)
    File.cp!(fixture, destination)
    source = File.read!(destination)
    lines = String.split(source, "\n")
    start_line = Enum.find_index(lines, &String.contains?(&1, "public byte[] Export")) + 1
    end_line = Enum.find_index(lines, &String.contains?(&1, "return Glb.Write")) + 2
    question = "Why does this exporter fail when geometry has no conventional level of detail?"

    state = %{
      state()
      | memory: %{state().memory | root: root},
        plan: [question],
        evidence: Evidence.new([question])
    }

    allowed = ~w(editor_hybrid_search editor_read_file editor_source_outline)

    router = fn
      "editor_hybrid_search", %{"query" => ^question} ->
        {:ok,
         %{
           chunks: [
             %{
               path: path,
               start_line: start_line,
               end_line: end_line,
               retrieval: %{score: 1.1, semantic_rank: 1, keyword_rank: 3}
             }
           ]
         }}

      "editor_read_file",
      %{"path" => ^path, "start_line" => ^start_line, "end_line" => ^end_line} ->
        selected =
          lines |> Enum.slice(start_line - 1, end_line - start_line + 1) |> Enum.join("\n")

        {:ok,
         %{
           path: path,
           start_line: start_line,
           end_line: end_line,
           content: selected,
           byte_size: byte_size(source),
           truncated: false
         }}

      "editor_source_outline", %{"path" => ^path} ->
        {:ok,
         %{
           path: path,
           parser: "tree-sitter-csharp",
           symbols: [%{line: start_line, kind: "method", name: "Export"}],
           candidates: []
         }}

      name, _ ->
        flunk("unexpected discovery tool #{name}")
    end

    result = Preflight.run(state, question, allowed, router)
    selected = Enum.map(result.preflight, &Enum.at(&1, 2)) |> Enum.join("\n")

    assert selected =~ "No conventional LODs"
    assert selected =~ "foreach (var lod in lods)"
    assert selected =~ "foreach (var section in lod.Sections)"
    assert selected =~ "return Glb.Write(lods)"
    assert length(result.preflight) > 6
    assert result.discovery.chunks_selected == 1
    assert result.discovery.objective_coverage == 1
    assert result.objective_evidence[1] != []
    assert result.evidence.facts[{path, start_line, "Export"}].status == :verified
  end

  @path "elixir/apps/demo/lib/demo/application.ex"
  @source "defmodule Demo.Application do\n  @doc \"Start\"\n  def start(_, _), do: :ok\nend\n"
  @question "Identify the architecture, entry points and incomplete implementations."

  defp state do
    %{
      memory: %{root: "/example", items: [], cues: MapSet.new(), round: 0, recalled: []},
      evidence: Evidence.new([@question]),
      lines: %{},
      plan: [@question],
      checked: %{},
      v6: true,
      reduced: 0,
      sources: [],
      notes: [],
      stale: 0,
      seen: MapSet.new(),
      recent: [],
      overlaps: 0
    }
  end

  defp page(text) do
    %{path: @path, start_line: 1, content: text, byte_size: byte_size(text), truncated: false}
  end

  defp router("editor_find_symbol", %{"name" => "start"}) do
    {:ok,
     %{
       symbols: [
         %{
           path: @path,
           name: "start",
           module: "Demo.Application",
           arity: 2,
           start_line: 2,
           def_line: 3
         }
       ]
     }}
  end

  defp router("editor_find_symbol", _), do: {:ok, %{symbols: []}}
  defp router("editor_list_files", _), do: {:ok, %{files: [%{path: @path}, %{path: "../bad.ex"}]}}
  defp router("editor_search_workspace", _), do: {:ok, %{matches: []}}

  defp router("editor_read_file", %{"path" => @path, "root" => "/example"}),
    do: {:ok, page(@source)}

  test "definition line wins over doc offset and only excerpts are available for citation" do
    s = Preflight.run(state(), @question, @tools, &router/2)
    assert s.discovery.queries == 5
    assert s.discovery.misses == 4
    assert s.discovery.agreements == 1
    assert s.discovery.mismatches == 0
    assert s.checked == %{}
    assert Map.has_key?(s.lines, {@path, 3})
    refute Map.has_key?(s.lines, {@path, 2})
    assert [%{content: guide}] = Investigation.guide([], ledger: s)
    assert guide =~ "local_source_lines"
    assert guide =~ "def start"
    refute guide =~ "@doc"

    args = %{"objective" => 1, "path" => @path, "line" => 3, "finding" => "Defines start/2"}
    call = %{name: "record_evidence", arguments: args}

    assert %{ok: true, result: result} =
             Investigation.execute(call, [ledger: s], fn _ -> flunk() end)

    assert result.quote == "def start(_, _), do: :ok"
  end

  test "an unavailable index falls back to permitted source reads" do
    s =
      Preflight.run(state(), @question, @tools, fn
        "editor_find_symbol", _ -> {:error, :not_indexed}
        name, args -> router(name, args)
      end)

    assert s.discovery.errors == 5
    assert s.discovery.agreements == 0
    assert s.discovery.files == 1
    assert s.preflight != []
  end

  test "unavailable tools never reach the router" do
    s = Preflight.run(state(), @question, [], fn name, _ -> send(self(), {:called, name}) end)
    refute_received {:called, _}
    assert s.preflight == []
  end

  test "marker search reads a bounded excerpt at its real line number" do
    s =
      Preflight.run(state(), "Check incomplete work", @tools, fn
        "editor_search_workspace", _ ->
          {:ok, %{matches: [%{path: "lib/stub.ex", line: 103}]}}

        "editor_read_file", %{"path" => "lib/stub.ex", "start_line" => 91} ->
          {:ok,
           %{
             path: "lib/stub.ex",
             start_line: 91,
             content: String.duplicate("\n", 12) <> "# TODO: port adapter\n",
             byte_size: 4000,
             truncated: false
           }}
      end)

    assert ["lib/stub.ex", 103, "# TODO: port adapter"] in s.preflight
    assert s.checked == %{}
    assert Evidence.summary(s.evidence).verified == 0
  end

  test "wrong arity is flagged even at the correct source line" do
    s =
      Preflight.run(state(), @question, @tools, fn
        "editor_read_file", _ -> {:ok, page(String.replace(@source, "_, _", "_"))}
        name, args -> router(name, args)
      end)

    assert s.discovery.agreements == 0
    assert s.discovery.mismatches == 1
  end

  test "a later edit removes earlier excerpts and invalidates checkpoints" do
    s = Preflight.run(state(), @question, @tools, &router/2)
    s = %{s | checked: %{1 => %{"path" => @path, "line" => 3}}}
    changed = page(String.replace(@source, "start", "other"))
    msg = %{content: Jason.encode!(%{ok: true, result: changed})}
    next = Investigation.advance(s, [%{name: "editor_read_file"}], [%{}, msg])
    assert next.preflight == []
    assert next.checked == %{}
    assert Evidence.summary(next.evidence).corroborated == 0
  end
end
