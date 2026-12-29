defmodule Llm.Evaluation.Groundside do
  @moduledoc "Pinned source-only Groundside benchmark. Never evaluates fixture code."

  @dir Path.expand("../../../benchmarks/groundside", __DIR__)
  @paths %{
    "apps/spacenova/lib/spacenova/story/groundside.ex" =>
      "db5e8a84a34c00cc0caadc4bcf167164bf07f5dddd04f070d59983a02a4e1fff",
    "apps/spacenova/lib/spacenova/story.ex" =>
      "6fb52f3bdfb2979166c1e35aa307de8be8de1439be5021f29805c242f4cac175",
    "apps/spacenova/test/spacenova/story/groundside_test.exs" =>
      "9815984093f3b62cf51b04cb8d403163059a193f3a5b51fbc18c76f6603df212"
  }

  @spec load!() :: {map(), [map()]}
  def load! do
    files =
      Map.new(@paths, fn {path, hash} ->
        body = File.read!(Path.join(@dir, Path.basename(path) <> ".txt"))
        if digest(body) != hash, do: raise("Fixture changed: #{path}")
        {path, body}
      end)

    cases = File.read!(Path.join(@dir, "cases.json")) |> Jason.decode!()
    ids = Enum.map(cases, & &1["id"])
    unless length(ids) == 30 and length(Enum.uniq(ids)) == 30, do: raise("Invalid question IDs")

    for q <- cases do
      snapshot = materialize(files, q)

      for [path, a, b] <- q["refs"] do
        lines = String.split(Map.fetch!(snapshot, path), "\n")
        unless a >= 1 and b >= a and b <= length(lines), do: raise("Invalid anchor in #{q["id"]}")
      end
    end

    {files, cases}
  end

  @spec check!(map(), [map()]) :: :ok
  def check!(files, cases) do
    for q <- cases do
      refs = Enum.map(q["refs"], fn [file, n, _] -> "#{file}:#{n}" end)
      text = "ANSWER #{q["answer"]}\nCITE #{Enum.join(refs, " ")}"
      true = grade(q, text, MapSet.new(refs)).passed
      false = grade(q, text, MapSet.new()).passed
      false = grade(q, "ANSWER UNKNOWN\nCITE #{Enum.join(refs, " ")}", MapSet.new(refs)).passed

      if q["edit"] do
        control = Enum.find(cases, &(&1["id"] == q["id"] <> "_control"))
        true = control["prompt"] == q["prompt"] and control["answer"] != q["answer"]
        true = materialize(files, control) == files and materialize(files, q) != files
      end
    end

    :ok
  end

  @spec drift(binary()) :: map()
  def drift(root) do
    Map.new(@paths, fn {p, sha} ->
      result =
        case File.read(Path.join(root, p)) do
          {:ok, data} -> if digest(data) == sha, do: :same, else: :different
          {:error, _} -> :unavailable
        end

      {p, result}
    end)
  end

  defp digest(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  @spec materialize(map(), map()) :: map()
  def materialize(files, %{"edit" => nil}), do: files

  def materialize(files, %{"edit" => [path, n, old, new]}) do
    Map.update!(files, path, fn body ->
      lines = String.split(body, "\n")
      line = Enum.fetch!(lines, n - 1)

      unless length(:binary.matches(line, old)) == 1,
        do: raise("Invalid mutation at #{path}:#{n}")

      List.replace_at(lines, n - 1, String.replace(line, old, new)) |> Enum.join("\n")
    end)
  end

  @spec question(map()) :: binary()
  def question(q) do
    instruction =
      case {q["id"], length(q["refs"])} do
        {id, 2} when id in ["groundside_001", "groundside_002"] ->
          "Cite exactly 2 distinct locations in the same file: the module attribute assignment and the function definition returning that attribute."

        {"groundside_014", 2} ->
          "Cite exactly 2 distinct locations: the attribute assignment and the receipt emission."

        {_, 2} ->
          "Cite exactly 2 distinct locations: one implementation line and one matching test line."

        {_, 1} ->
          "Cite exactly 1 decisive location."
      end

    format =
      cond do
        String.contains?(q["prompt"], "name/arity") ->
          "Use a bare function name and arity like run/2. Omit the module prefix."

        String.contains?(q["prompt"], "atom") ->
          "Give just the atom name without a colon, quotes or explanation."

        true ->
          ""
      end

    Enum.join([q["prompt"], instruction, format], " ") |> String.trim()
  end

  @spec prompt(map()) :: binary()
  def prompt(q) do
    """
    #{question(q)}
    Use only the supplied workspace. Inspect the actual lines with editor_read_file.
    Use exactly two lines. On the first line write ANSWER followed by a space and
    only the requested value (or UNKNOWN). On the second write CITE followed by
    one or more space-separated relative/path.ex:42 locations. Use single lines,
    no ranges. Repeat the full relative path for each location, even in the same file.
    No markdown, explanation or extra citations.
    """
  end

  @spec grade(map(), binary(), MapSet.t()) :: map()
  def grade(q, text, seen) do
    text = text |> String.trim() |> String.replace("\r\n", "\n")
    text = Regex.replace(~r/\A```(?:text|plaintext)?\n([^\n]+\n[^\n]+)\n```\z/i, text, "\\1")

    text =
      Regex.replace(~r/^(?:\*\*)?(ANSWER|CITE):?(?:\*\*)?:?[ \t]+/mi, text, fn _, label ->
        String.upcase(label) <> " "
      end)

    case Regex.run(~r/\AANSWER ([^\n]+)\nCITE ([^\n]+)\z/, text) do
      [_, answer, locations] ->
        refs =
          locations
          |> String.split()
          |> Enum.map(fn token ->
            token
            |> String.trim_trailing(",")
            |> String.trim("`")
            |> String.replace_prefix("./", "")
          end)
          |> Enum.uniq()

        expected = q["refs"]

        hits = fn [file, first, last], token ->
          Enum.any?(first..last, fn n -> token == "#{file}:#{n}" end)
        end

        valid =
          Enum.filter(refs, fn ref ->
            MapSet.member?(seen, ref) and Enum.any?(expected, &hits.(&1, ref))
          end)

        missing = Enum.reject(expected, fn range -> Enum.any?(valid, &hits.(range, &1)) end)
        cited = length(valid) == length(refs) and missing == []

        actual =
          answer
          |> String.trim()
          |> String.trim("`")
          |> String.trim_leading(":")
          |> String.replace(", ", ",")

        correct = actual == q["answer"]

        %{
          correct: correct,
          cited: cited,
          passed: correct and cited,
          answer: actual,
          citations: refs,
          matched: length(valid),
          status: :answered,
          required_groups: length(expected),
          missing_groups: missing,
          rejected_citations: refs -- valid
        }

      _ ->
        %{
          correct: false,
          cited: false,
          passed: false,
          answer: nil,
          citations: [],
          matched: 0,
          status: :invalid_format,
          required_groups: length(q["refs"]),
          missing_groups: q["refs"],
          rejected_citations: []
        }
    end
  end

  @spec summary([map()]) :: map()
  def summary(rows) do
    passed = Enum.count(rows, & &1.passed)
    usd = Enum.sum(Enum.map(rows, & &1.usd))
    known = Enum.all?(rows, & &1.priced)
    controls = Enum.filter(rows, &String.ends_with?(&1.id, "_control"))
    defects = Enum.filter(rows, & &1.seeded)

    %{
      status_counts: Enum.frequencies_by(rows, & &1.status),
      scorable: Enum.count(rows, &(&1.status == :answered)),
      attempted: length(rows),
      passed: passed,
      correct_answers: Enum.count(rows, & &1.correct),
      valid_citations: Enum.sum(Enum.map(rows, & &1.matched)),
      submitted_citations: Enum.sum(Enum.map(rows, &length(&1.citations))),
      seeded_defects: length(defects),
      supported_detections: Enum.count(defects, & &1.passed),
      controls: length(controls),
      false_alarms: Enum.count(controls, &(&1.answer == "yes")),
      errors_or_invalid: Enum.count(rows, &(&1.status != :answered)),
      reported_usd: usd,
      costs_complete: known,
      usd_per_pass: if(known and passed > 0, do: usd / passed, else: nil)
    }
  end
end
