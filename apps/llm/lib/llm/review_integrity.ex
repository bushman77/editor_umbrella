defmodule Llm.ReviewIntegrity do
  @moduledoc """
  Classify selected source lines as leads. Keep quote provenance, source
  observations and claim interpretation separate. No inference or file I/O.
  """

  @topics [
    {~r/architectur|umbrella/i,
     ~r/\b(apps_path:|use Mix\.Project|use Phoenix\.|Supervisor\.start_link)/},
    {~r/modules?/i, ~r/^defmodule\s/},
    {~r/entry points?|boot|startup/i,
     ~r/^(def start\(|mod:|use (Application|Phoenix.Endpoint)|plug .*Router)/},
    {~r/incomplete|unimplemented|gaps?|stubs?/i,
     ~r/\b(TODO|FIXME|not implemented|not yet|unsupported|pending|stub|not ported|unimplemented)\b/i}
  ]

  @spec leads(map()) :: list()
  def leads(s) do
    rows = s.preflight ++ Enum.take(Llm.SourceMemory.excerpts(s.memory), 12)

    for {topic, id} <- Enum.with_index(s.plan, 1) do
      patterns = for {question, pattern} <- @topics, Regex.match?(question, topic), do: pattern

      locations =
        rows
        |> Enum.filter(fn [p, n, line] ->
          s.lines[{p, n}] == :crypto.hash(:sha256, line) and
            Enum.any?(patterns, &Regex.match?(&1, line))
        end)
        |> Enum.uniq_by(&hd/1)
        |> Enum.take(3)
        |> Enum.map(fn [p, n, _] -> [p, n] end)

      [id, locations]
    end
  end

  @spec receipts(map()) :: String.t()
  def receipts(s) do
    rows =
      for {i, fact} <- Enum.sort(s.checked) do
        path = fact["path"]
        n = fact["line"]

        source =
          cond do
            Enum.any?(s.sources, fn [p, a, b, _] ->
              p == path and is_integer(b) and n >= a and n <= b
            end) ->
              "tool read"

            Enum.any?(s.preflight, fn [p, first, _] -> p == path and first == n end) ->
              "local scan"

            true ->
              "rechecked source"
          end

        "- Objective #{i} · #{source} · `#{path}:#{n}`"
      end

    if rows == [], do: "", else: "\n\n### Checked quote locations\n\n" <> Enum.join(rows, "\n")
  end

  @spec guidance() :: String.t()
  def guidance do
    """
    Treat history, journal entries, previous answers, search hits and the index as leads only.
    objective_locations maps objective IDs to candidate [path,line] pairs, not proof.
    Prefer the exact lines shown. Read missing lines before citing. Never expand a single line
    into an unread range. Repeat the full relative path instead of using bare :49 references.
    Separate observed implementation, documented limitation, suspected defect and unresolved items.
    To claim a defect, cite the expected contract and the conflicting implementation.
    An empty initial state, a comment, or a limited feature alone cannot establish a defect.
    Check consumers and callbacks. If evidence is missing, say what remains to verify.
    """
  end

  @spec caution(String.t()) :: String.t()
  def caution(answer) do
    flags = [
      {~r/\b(?:stub|placeholder|defect)\b[^\n]{0,220}\b(?:empty|init\/1|initial state)\b|\bempty (?:struct|state|map)\b[^\n]{0,220}\b(?:stub|defect|placeholder)\b/i,
       "An empty initial state does not establish a stub. Check the callbacks and required behaviour."},
      {~r/\b(?:journal|prior session|previous session|earlier runs?)\b/i,
       "Historical context requires independent confirmation from current source."},
      {~r/\b(?:comment|status table|documentation)\b[^\n]{0,160}\b(?:missing|not implemented|does not|will not|gap)\b/i,
       "A documented gap needs a check of the implementation and its consumers."}
    ]

    warnings = for {pattern, message} <- flags, Regex.match?(pattern, answer), do: "- " <> message

    case warnings do
      [] -> ""
      warnings -> "\n\n### Claims to check\n\n" <> Enum.join(warnings, "\n")
    end
  end
end
