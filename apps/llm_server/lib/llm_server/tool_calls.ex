defmodule LlmServer.ToolCalls do
  @moduledoc """
  Translation between generated text and OpenAI `tool_calls`, both ways.

  Going out: `extract/1` pulls well-formed function-call blocks out of the
  generated text so the response carries them as structured `tool_calls`,
  which is what `Llm.ToolLoop` looks for. Two block shapes are recognised,
  both of which `Llm.ModelOutput` also tolerates:

    * Qwen3's own: `<tool_call>{"name": ..., "arguments": {...}}</tool_call>`
    * Qwen3-Coder XML: `<function=name><parameter=key>value</parameter></function>`

  A block whose JSON does not parse, or that the model never closed, is
  **left in `content` as raw text** rather than guessed at. That is
  deliberate: llama.cpp behaves the same way, and `Llm.ModelOutput` in the
  editor already recovers calls from text, including the bare-JSON shape this
  module does not touch. Cutting a bare JSON object out of `content` here
  would eat JSON that an answer about code legitimately contains.

  Going in: `encode_tool/1` renders one incoming tool schema the way Qwen3's
  template writes it into the system turn.
  """

  @tagged_json ~r/<tool_call>\s*(\{.*?\})\s*<\/tool_call>/s
  @xml_function ~r/<function=([^>\s]+)\s*>(.*?)<\/function>/s
  @xml_parameter ~r/<parameter=([^>\s]+)\s*>(.*?)<\/parameter>/s

  @type tool_call :: %{optional(String.t()) => String.t() | map()}

  @doc """
  Splits generated text into the visible content and the tool calls it held.

  Returns `{content, tool_calls}`. `content` has the recognised blocks cut
  out and is trimmed; `tool_calls` is in OpenAI wire shape with `arguments`
  as a JSON string, which is what `Llm.Client` decodes.

  ## Examples

      iex> {content, [call]} =
      ...>   LlmServer.ToolCalls.extract(
      ...>     ~s(ok\\n<tool_call>\\n{"name": "ping", "arguments": {"n": 1}}\\n</tool_call>)
      ...>   )
      iex> {content, call["function"]}
      {"ok", %{"name" => "ping", "arguments" => ~s({"n":1})}}

  A malformed block stays in the content, for `Llm.ModelOutput` to deal with:

      iex> LlmServer.ToolCalls.extract(~s(<tool_call>{"name": broken}</tool_call>))
      {~s(<tool_call>{"name": broken}</tool_call>), []}
  """
  @spec extract(String.t()) :: {String.t(), [tool_call()]}
  def extract(text) when is_binary(text) do
    case extract_matches(text, @tagged_json, &tagged_call/2) do
      {_content, []} -> extract_matches(text, @xml_function, &xml_call/2)
      result -> result
    end
  end

  def extract(_text), do: {"", []}

  # One index-only scan gives both the span to cut and the captures to read,
  # so the block and its contents can never drift apart.
  defp extract_matches(text, regex, builder) do
    {calls, spans} =
      regex
      |> Regex.scan(text, return: :index)
      |> Enum.reduce({[], []}, fn [full | captures], {calls, spans} ->
        case builder.(text, captures) do
          {:ok, call} -> {[call | calls], [full | spans]}
          :error -> {calls, spans}
        end
      end)

    case Enum.reverse(calls) do
      [] -> {String.trim(text), []}
      calls -> {cut(text, spans), number(calls)}
    end
  end

  # -- <tool_call>{json}</tool_call> -----------------------------------------

  defp tagged_call(text, [json_span]) do
    with {:ok, %{"name" => name} = decoded} when is_binary(name) <-
           text |> slice(json_span) |> Jason.decode(),
         {:ok, arguments} <- decode_arguments(Map.get(decoded, "arguments")) do
      {:ok, {name, arguments}}
    else
      _other -> :error
    end
  end

  defp decode_arguments(arguments) when is_map(arguments), do: {:ok, arguments}
  defp decode_arguments(nil), do: {:ok, %{}}

  # Models sometimes double-encode the arguments object.
  defp decode_arguments(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _other -> :error
    end
  end

  defp decode_arguments(_arguments), do: :error

  # -- <function=name><parameter=key>value</parameter></function> -------------

  defp xml_call(text, [name_span, body_span]) do
    arguments =
      @xml_parameter
      |> Regex.scan(slice(text, body_span), capture: :all_but_first)
      |> Map.new(fn [key, value] -> {key, xml_value(value)} end)

    {:ok, {slice(text, name_span), arguments}}
  end

  # Parameter values arrive as raw text. Strings stay strings, but numbers,
  # booleans, lists and objects are decoded so `max_bytes: 4000` reaches the
  # editor's tools as an integer.
  defp xml_value(value) do
    value = value |> String.trim_leading("\n") |> String.trim_trailing("\n")

    case Jason.decode(value) do
      {:ok, decoded} when not is_binary(decoded) and not is_nil(decoded) -> decoded
      _other -> value
    end
  end

  # -- shared -----------------------------------------------------------------

  defp slice(text, {start, length}), do: binary_part(text, start, length)

  # Cuts the matched blocks out back-to-front so earlier offsets stay valid.
  defp cut(text, spans) do
    spans
    |> Enum.sort_by(fn {start, _length} -> start end, :desc)
    |> Enum.reduce(text, fn {start, length}, acc ->
      binary_part(acc, 0, start) <>
        binary_part(acc, start + length, byte_size(acc) - start - length)
    end)
    |> String.trim()
  end

  # The index keeps ids unique when a model emits the same tool twice in one
  # turn; the editor matches tool results back by this id.
  defp number(calls) do
    calls
    |> Enum.with_index()
    |> Enum.map(fn {{name, arguments}, index} ->
      %{
        "id" => "call_#{name}_#{index}",
        "type" => "function",
        "function" => %{"name" => name, "arguments" => Jason.encode!(arguments)}
      }
    end)
  end

  @doc """
  One tool schema as Qwen3's template writes it: the whole tool object as
  JSON, wrapped in `{"type": "function", ...}` when the caller sent only the
  bare function body.

  ## Examples

      iex> LlmServer.ToolCalls.encode_tool(%{"function" => %{"name" => "ping"}})
      ~s({"type":"function","function":{"name":"ping"}})

      iex> LlmServer.ToolCalls.encode_tool(%{function: %{name: "ping"}})
      ~s({"type":"function","function":{"name":"ping"}})
  """
  @spec encode_tool(map()) :: String.t()
  def encode_tool(tool) when is_map(tool) do
    tool
    |> stringify()
    |> wrap_function()
    |> encode_ordered()
  end

  defp wrap_function(%{"function" => function} = tool) do
    %{"type" => Map.get(tool, "type", "function"), "function" => function}
  end

  defp wrap_function(%{"name" => _name} = function) do
    %{"type" => "function", "function" => function}
  end

  defp wrap_function(tool), do: tool

  # `type` first, as the Python template writes it. Keys nested inside
  # `function` keep whatever order the map gives, which the model does not
  # care about -- this is about the schema reading the way Qwen saw it in
  # training, not about byte-for-byte equality.
  defp encode_ordered(%{"type" => type, "function" => function}) do
    ~s({"type":) <> Jason.encode!(type) <> ~s(,"function":) <> Jason.encode!(function) <> "}"
  end

  defp encode_ordered(other), do: Jason.encode!(other)

  # Tool schemas written in Elixir arrive with atom keys; over HTTP they
  # arrive with string keys. Render both identically.
  defp stringify(%{} = map) when not is_struct(map) do
    Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)
  end

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  defp stringify(value) when is_atom(value) and not is_boolean(value) and not is_nil(value) do
    Atom.to_string(value)
  end

  defp stringify(value), do: value
end
