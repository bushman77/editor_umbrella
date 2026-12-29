defmodule Llm.SourceMemory do
  @moduledoc """
  Symbrella working memory for one investigation. The on-disk index contains
  source locations and fingerprints only. Rehydrate through the editor router
  under the current workspace policy. Recall never marks an objective complete.
  """
  require Logger
  alias SymbrellaCore.{WorkingMemory, Scoring}

  @day 86_400_000
  @capacity 96
  @max_index 262_144

  @spec open(binary(), binary(), binary()) :: map()
  def open(root, question, directory) do
    root = Path.expand(root)
    key = hash(root <> <<0>> <> branch(root))
    file = Path.join(directory, key <> ".json")
    now = System.system_time(:millisecond)
    cues = words(question)
    state = %{root: root, file: file, cues: cues, items: [], recalled: [], round: 0}

    candidates =
      file
      |> load()
      |> Enum.filter(&valid?(&1, now))
      |> Enum.map(fn row ->
        similarity = Scoring.jaccard(cues, words(row["path"]))
        decay = Scoring.recency_factor(max(0, now - row["at"]), 7 * @day)
        {Scoring.relevance_first_score(similarity, decay, 0.45), row}
      end)
      |> Enum.filter(fn {score, _} -> score > 0 end)
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.uniq_by(fn {_, row} -> {row["path"], row["line"]} end)
      |> Enum.take(12)

    recalled = Enum.flat_map(candidates, fn {_, row} -> restore(root, row) end)

    Logger.info(
      "Symbrella candidates=#{length(candidates)} recalled=#{length(recalled)} " <>
        "unavailable_or_changed=#{length(candidates) - length(recalled)}"
    )

    %{state | recalled: recalled}
  end

  defp branch(root) do
    case System.cmd("git", ["-C", root, "rev-parse", "--abbrev-ref", "HEAD"],
           stderr_to_stdout: true
         ) do
      {name, 0} -> String.trim(name)
      _ -> "workspace"
    end
  rescue
    _ -> "workspace"
  end

  defp load(file) do
    with {:ok, %{size: n, type: :regular}} when n <= @max_index <- File.lstat(file),
         {:ok, bytes} <- File.read(file),
         {:ok, rows} when is_list(rows) <- Jason.decode(bytes) do
      Enum.take(rows, 256)
    else
      _ -> []
    end
  end

  defp valid?(%{"path" => p, "line" => n, "hash" => h, "at" => at}, now)
       when is_binary(p) and is_integer(n) and is_binary(h) and is_integer(at) do
    byte_size(p) in 1..512 and Path.type(p) == :relative and
      ".." not in Path.split(p) and n in 1..1_000_000 and byte_size(h) == 64 and
      (now - at) in 0..(30 * @day)
  end

  defp valid?(_, _), do: false

  defp restore(root, %{"path" => path, "line" => n, "hash" => expected}) do
    args = %{
      "root" => root,
      "path" => path,
      "start_line" => n,
      "end_line" => n,
      "max_bytes" => 4096
    }

    with {:ok, %{path: ^path, start_line: ^n, content: text}} <-
           Llm.ToolRouter.call("editor_read_file", args),
         true <- byte_size(text) < 4096,
         line = String.trim(text),
         true <- hash(line) == expected do
      [{path, n, line}]
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  @spec tick(map() | nil) :: map() | nil
  def tick(nil), do: nil

  def tick(m) do
    now = m.round + 1
    %{m | round: now, items: WorkingMemory.decay(m.items, now, 5), recalled: []}
  end

  @spec admit(map() | nil, binary(), pos_integer(), binary()) :: map() | nil
  def admit(nil, _, _, _), do: nil

  def admit(m, path, n, line) do
    id = {path, n}
    old = Enum.reject(m.items, &(&1.id == id and &1.payload.line != line))
    relevance = Scoring.jaccard(m.cues, words(line))
    declaration = String.starts_with?(line, ["def", "test ", "describe ", "case ", "with "])

    if byte_size(line) in 5..400 and (declaration or relevance > 0) do
      score = min(1.0, 0.08 + relevance * 3 + if(declaration, do: 0.12, else: 0.0))

      item =
        WorkingMemory.normalize(%{id: id, source: :editor, line: line, score: score}, m.round)

      items =
        old
        |> WorkingMemory.upsert(item, %{merge_duplicates?: true})
        |> rank()
        |> WorkingMemory.trim(@capacity)

      %{m | items: items}
    else
      %{m | items: old}
    end
  end

  defp rank(items) do
    Enum.sort_by(
      items,
      fn item ->
        Scoring.relevance_first_score(item.score, item.activation / item.score, 0.45)
      end,
      :desc
    )
  end

  @spec excerpts(map() | nil) :: list()
  def excerpts(nil), do: []

  def excerpts(m) do
    m.items
    |> rank()
    |> Enum.take(20)
    |> Enum.map(fn item ->
      {path, n} = item.id
      [path, n, item.payload.line]
    end)
  end

  defp words(text) do
    text
    |> String.slice(0, 4000)
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.reject(&(byte_size(&1) < 3 or &1 in ~w(the and for from this with apps lib test exs)))
    |> MapSet.new()
  end

  @spec save(map() | nil) :: :ok
  def save(nil), do: :ok
  def save(%{items: []}), do: :ok

  def save(m) do
    now = System.system_time(:millisecond)

    added =
      for item <- rank(m.items) do
        {path, n} = item.id
        %{"path" => path, "line" => n, "hash" => hash(item.payload.line), "at" => now}
      end

    :global.trans({{__MODULE__, m.file}, self()}, fn ->
      rows =
        (added ++ load(m.file))
        |> Enum.filter(&valid?(&1, now))
        |> Enum.uniq_by(&{&1["path"], &1["line"]})
        |> Enum.take(192)
        |> Enum.map(&Map.take(&1, ~w(path line hash at)))

      File.mkdir_p!(Path.dirname(m.file))
      tmp = m.file <> "." <> Base.encode16(:crypto.strong_rand_bytes(10))

      try do
        File.write!(tmp, "", [:exclusive])
        File.chmod!(tmp, 0o600)
        File.write!(tmp, Jason.encode!(rows))
        File.rename!(tmp, m.file)
      after
        File.rm(tmp)
      end

      Logger.info("Symbrella retained=#{length(added)} indexed=#{length(rows)}")
    end)

    :ok
  rescue
    _ ->
      Logger.warning("Could not update Symbrella source index")
      :ok
  end

  defp hash(value), do: Base.encode16(:crypto.hash(:sha256, value))
end
