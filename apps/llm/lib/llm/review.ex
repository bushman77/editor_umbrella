defmodule Llm.Review do
  @moduledoc "Bounded, per-assignment helpers for read-only Symbrella investigations."

  @spec objectives([String.t()]) :: [String.t()]
  def objectives(clauses) do
    topics =
      clauses
      |> Enum.flat_map(&split_numbered/1)
      |> Enum.reject(
        &Regex.match?(
          ~r/^(?:do not (?:modify|edit|write)(?:\s+.+)?|explore the current workspace\.?$|read[- ]only\.?$|please (?:answer|investigate) (?:these )?(?:questions|objectives)\s*:?)$/i,
          &1
        )
      )
      |> Enum.flat_map(fn clause ->
        case Regex.run(~r/^(Identify|List|Describe|Review) (.+)$/i, clause) do
          [_, verb, body] ->
            parts = String.split(body, ~r/,\s*(?:and\s+)?|\s+and\s+/i, trim: true)
            if length(parts) >= 3, do: Enum.map(parts, &(verb <> " " <> &1)), else: [clause]

          _ ->
            [clause]
        end
      end)
      |> Enum.uniq()
      |> Enum.take(8)

    if topics == [], do: clauses, else: topics
  end

  # Number markers are formatting, not objectives. Accept inline and multiline
  # numbered lists while leaving decimal numbers inside prose untouched.
  defp split_numbered(text) do
    text = String.trim(text)

    clauses =
      Regex.split(~r/(?:^|\s)(?:\d{1,2}[.)])\s+(?=[[:alpha:]])/m, text,
        include_captures: false,
        trim: true
      )

    # Once a numbered objective list starts, the introductory prose is not
    # itself an objective. Keep the entire list before applying any cap.
    if Regex.match?(~r/(?:^|\s)\d{1,2}[.)]\s+[[:alpha:]]/m, text) and
         not Regex.match?(~r/^\s*\d{1,2}[.)]\s+[[:alpha:]]/m, text),
       do: Enum.drop(clauses, 1),
       else: clauses
  end

  # Cache only inside one tool batch. A later request always goes through
  # the workspace router again, even for the same arguments.
  @spec batch([map()], (map() -> map())) :: [map()]
  def batch(calls, run) do
    {answers, _} =
      Enum.map_reduce(calls, %{}, fn
        %{name: "editor_read_file", arguments: args} = call, cache ->
          case Map.fetch(cache, args) do
            {:ok, id} ->
              {%{
                 ok: true,
                 result: %{
                   v6_reused: true,
                   duplicate_of: id,
                   note: "Use the first result in this batch."
                 }
               }, cache}

            :error ->
              result = run.(call)
              cache = if result[:ok], do: Map.put(cache, args, call.id), else: cache
              {result, cache}
          end

        call, cache ->
          {run.(call), cache}
      end)

    answers
  end

  # Revalidate against the locally returned page. Only collapse a large
  # repeated page when every full line was seen and the page is identical.
  @spec compact(map(), map(), map()) :: map()
  def compact(
        %{ok: true, result: %{path: path, start_line: first, content: text} = page} = result,
        %{name: "editor_read_file"},
        ledger
      )
      when is_integer(first) and is_binary(text) and byte_size(text) > 2400 do
    rows = text |> String.split("\n") |> Enum.with_index(first)
    rows = if String.ends_with?(text, "\n"), do: Enum.drop(rows, -1), else: rows

    file = get_in(ledger, [:evidence, :files, path])

    if is_map(file) and page[:truncated] != true and rows != [] and
         file.size == page[:byte_size] and
         Enum.map_join(rows, "", fn {_, n} -> file.rows[n] || "" end) == text and
         Enum.all?(rows, fn {line, n} ->
           ledger.lines[{path, n}] == :crypto.hash(:sha256, String.trim(line))
         end) do
      samples =
        rows
        |> Enum.filter(fn {line, _} -> String.trim(line) != "" and byte_size(line) <= 240 end)
        |> Enum.take_every(max(1, div(length(rows), 6)))
        |> Enum.take(6)
        |> Enum.map(fn {line, n} -> [n, String.trim(line)] end)

      %{
        ok: true,
        result: %{
          v6_reused: true,
          path: path,
          first: first,
          last: elem(List.last(rows), 1),
          samples: samples,
          note: "Previously read range. Request only the specific lines needed."
        }
      }
    else
      result
    end
  end

  def compact(result, _, _), do: result

  @spec gaps(map()) :: [integer()]
  def gaps(s) do
    for {_, i} <- Enum.with_index(s.plan, 1), not Map.has_key?(s.checked, i), do: i
  end

  @spec warning(map()) :: String.t()
  def warning(s) do
    case gaps(s) do
      [] ->
        ""

      ids ->
        missing = Enum.map_join(ids, "\n", fn i -> "- #{i}. #{Enum.at(s.plan, i - 1)}" end)

        "**Incomplete evidence** — no checked quote for the following objectives.\n" <>
          missing <> "\n\n"
    end
  end

  # Existence is a separate metric. Never add post-answer reads to the
  # ledger, mark them covered, or return their content to the model.
  @spec locate(list(), String.t(), function()) :: [String.t()]
  def locate(results, root, read) do
    results
    |> Enum.filter(fn {status, _} -> status in [:unknown, :unread] end)
    |> Enum.uniq()
    |> Enum.take(8)
    |> Enum.flat_map(fn {_, ref} ->
      with [_, path, first | rest] <-
             Regex.run(
               ~r/^([a-zA-Z0-9_.\/-]+\.(?:exs?|m?js|html|heex|ts|css|md)):([1-9]\d{0,6})(?:[-–]([1-9]\d{0,6}))?$/u,
               ref
             ),
           last = List.first(rest) || "",
           true <- byte_size(path) <= 512 and Path.type(path) == :relative,
           true <-
             Enum.all?(String.split(path, "/"), &(&1 != "" and not String.starts_with?(&1, "."))),
           a = String.to_integer(first),
           b = if(last == "", do: a, else: String.to_integer(last)),
           true <- b >= a and b - a < 96,
           {:ok, %{path: ^path, start_line: ^a, end_line: ^b, content: text} = page} <-
             read.("editor_read_file", %{
               "root" => root,
               "path" => path,
               "start_line" => a,
               "end_line" => b,
               "max_bytes" => 24_576
             }),
           true <- is_binary(text) and String.valid?(text) and String.trim(text) != "",
           # A complete requested range can have a cursor when more lines follow.
           true <- page[:truncated] != true or String.ends_with?(text, "\n"),
           rows = String.split(text, "\n"),
           count = length(rows) - if(String.ends_with?(text, "\n"), do: 1, else: 0),
           true <- count == b - a + 1 do
        [ref]
      else
        _ -> []
      end
    end)
  rescue
    _ -> []
  end
end
