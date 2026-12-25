defmodule Llm.ToolLoop.Page do
  @moduledoc """
  Fits file and directory results to the serialized message allowance.
  Keep complete lines or entries and a cursor for a follow-up tool call.

  Every page it shortens is re-annotated by `Llm.ToolLoop.annotate_tool_result/2`
  *inside* the search for a size that fits, so the continuation instruction is
  measured along with the content and cannot be cut off by the very truncation
  it describes.
  """

  @spec encode(map(), pos_integer(), String.t() | nil) :: String.t()
  def encode(reply, limit, tool_name \\ nil) do
    encoded = Jason.encode!(reply)

    if String.length(encoded) <= limit do
      encoded
    else
      shorten(reply, encoded, limit, tool_name)
    end
  end

  defp shorten(
         %{
           ok: true,
           result:
             %{files: files, start_entry: first, count: _, next_entry: _, truncated: _} = list
         },
         _encoded,
         limit,
         tool_name
       ) do
    fit(length(files), limit, fn count ->
      Llm.ToolLoop.annotate_tool_result(
        %{
          ok: true,
          result: %{
            list
            | files: Enum.take(files, count),
              count: count,
              next_entry: first + count,
              truncated: true
          }
        },
        tool_name
      )
    end)
  end

  defp shorten(
         %{
           ok: true,
           result:
             %{
               content: text,
               start_line: first,
               end_line: _,
               next_line: _,
               returned_bytes: _,
               truncated: _
             } = file
         },
         _encoded,
         limit,
         tool_name
       ) do
    breaks = :binary.matches(text, "\n") |> List.to_tuple()

    fit(tuple_size(breaks), limit, fn count ->
      {offset, _} = elem(breaks, count - 1)

      Llm.ToolLoop.annotate_tool_result(
        %{
          ok: true,
          result: %{
            file
            | content: binary_part(text, 0, offset + 1),
              returned_bytes: offset + 1,
              end_line: first + count - 1,
              next_line: first + count,
              truncated: true
          }
        },
        tool_name
      )
    end)
  end

  defp shorten(
         %{ok: true, result: %{matches: matches, count: _, truncated: _} = search},
         _encoded,
         limit,
         tool_name
       ) do
    fit(length(matches), limit, fn count ->
      Llm.ToolLoop.annotate_tool_result(
        %{
          ok: true,
          result: %{search | matches: Enum.take(matches, count), count: count, truncated: true}
        },
        tool_name
      )
    end)
  end

  defp shorten(_reply, encoded, limit, _tool_name), do: Llm.Budget.truncate(encoded, limit)

  # Escaping quotes and newlines changes the size of the JSON. Measure the
  # encoded prefix, not the input file's byte count.
  defp fit(count, limit, build) do
    fallback =
      Jason.encode!(%{
        ok: false,
        error:
          "One entry alone exceeds the result limit. Retry with a smaller max_entries or " <>
            "max_bytes, or search for a specific symbol instead of listing or reading in bulk."
      })

    fit(1, count, limit, build, fallback)
  end

  defp fit(low, high, _, _, best) when low > high, do: best

  defp fit(low, high, limit, build, best) do
    mid = div(low + high, 2)
    encoded = Jason.encode!(build.(mid))

    if String.length(encoded) <= limit,
      do: fit(mid + 1, high, limit, build, encoded),
      else: fit(low, mid - 1, limit, build, best)
  end
end
