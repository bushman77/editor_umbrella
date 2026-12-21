defmodule LlmServer.ChatTemplate do
  @moduledoc """
  Qwen3's chat template, ported from Jinja to Elixir.

  `Bumblebee.Text.generation/3` takes a prompt string, not a message list, so
  the OpenAI-shaped request the editor sends has to be rendered here. The
  behaviour reproduced is the `chat_template` in the Qwen3 tokenizer config:

    * a single system turn, which also carries the tool definitions,
    * `<|im_start|>role\\n...<|im_end|>\\n` around every turn,
    * assistant tool calls as `<tool_call>{json}</tool_call>` blocks,
    * consecutive `role: "tool"` messages grouped into one user turn, each
      wrapped in `<tool_response>`,
    * the thinking soft switch: an empty `<think></think>` block is appended
      to the generation prompt when thinking is off, and nothing when it is on.

  Reasoning that came back in an earlier assistant turn is dropped, the way
  the template does: only the text after the last `</think>` is kept.

  ## Options

    * `:tools` - OpenAI tool schemas (string- or atom-keyed maps). Rendered
      into the system turn.
    * `:thinking` - `true` (default) leaves the model free to open its own
      `<think>` block; `false` pre-closes an empty one.
    * `:add_generation_prompt` - `true` (default) ends the prompt with an open
      assistant turn.

  ## Examples

      iex> LlmServer.ChatTemplate.render(
      ...>   [%{"role" => "user", "content" => "hi"}],
      ...>   thinking: false
      ...> )
      "<|im_start|>user\\nhi<|im_end|>\\n<|im_start|>assistant\\n<think>\\n\\n</think>\\n\\n"
  """

  @im_start "<|im_start|>"
  @im_end "<|im_end|>"

  @tools_header """
  # Tools

  You may call one or more functions to assist with the user query.

  You are provided with function signatures within <tools></tools> XML tags:
  <tools>\
  """

  @tools_footer """
  </tools>

  For each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:
  <tool_call>
  {"name": <function-name>, "arguments": <args-json-object>}
  </tool_call>\
  """

  @type message :: map()

  @doc "The literal text Qwen3 puts around the tool schemas, for tests."
  @spec tools_header() :: String.t()
  def tools_header, do: @tools_header

  @doc "The literal `<tool_call>` instruction Qwen3 puts after the schemas."
  @spec tools_footer() :: String.t()
  def tools_footer, do: @tools_footer

  @doc """
  Renders an OpenAI-style message list into a Qwen3 prompt string.

  Messages may use string or atom keys. Content given as a list of parts
  (the multimodal shape) keeps only its `"text"` parts: this backend is
  text-only, and `LlmServer.Router` rejects image parts before getting here.
  """
  @spec render([message()], keyword()) :: String.t()
  def render(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    messages = Enum.map(messages, &normalize/1)
    {system, rest} = split_system(messages)
    tools = Keyword.get(opts, :tools, [])

    IO.iodata_to_binary([
      system_turn(system, tools),
      turns(rest),
      generation_prompt(opts)
    ])
  end

  # -- system turn ------------------------------------------------------------

  # Tools always live in the system turn. With tools and no system message the
  # header stands alone; with neither, there is no system turn at all.
  defp system_turn(nil, []), do: []

  defp system_turn(system, []) do
    [@im_start, "system\n", system.content, @im_end, "\n"]
  end

  defp system_turn(system, tools) do
    preamble = if system, do: [system.content, "\n\n"], else: []

    [
      @im_start,
      "system\n",
      preamble,
      @tools_header,
      Enum.map(tools, &["\n", LlmServer.ToolCalls.encode_tool(&1)]),
      "\n",
      @tools_footer,
      @im_end,
      "\n"
    ]
  end

  defp split_system([%{role: "system"} = system | rest]), do: {system, rest}
  defp split_system(messages), do: {nil, messages}

  # -- turns --------------------------------------------------------------------

  # Tool results are grouped: a run of them shares one user turn, so each turn
  # is rendered knowing whether a tool message precedes and follows it.
  defp turns(messages), do: turns(messages, nil)

  defp turns([], _previous), do: []

  defp turns([message | rest], previous) do
    [turn(message, previous, List.first(rest)) | turns(rest, message)]
  end

  defp turn(%{role: "tool"} = message, previous, next) do
    [
      if(match?(%{role: "tool"}, previous), do: [], else: [@im_start, "user"]),
      "\n<tool_response>\n",
      message.content,
      "\n</tool_response>",
      if(match?(%{role: "tool"}, next), do: [], else: [@im_end, "\n"])
    ]
  end

  defp turn(%{role: "assistant"} = message, _previous, _next) do
    content = strip_reasoning(message.content)

    [
      @im_start,
      "assistant\n",
      content,
      tool_call_blocks(message.tool_calls, content),
      @im_end,
      "\n"
    ]
  end

  defp turn(%{role: role} = message, _previous, _next) do
    [@im_start, role, "\n", message.content, @im_end, "\n"]
  end

  defp tool_call_blocks([], _content), do: []

  defp tool_call_blocks(tool_calls, content) do
    tool_calls
    |> Enum.with_index()
    |> Enum.map(fn {call, index} ->
      separator = if index > 0 or content != "", do: "\n", else: []

      [
        separator,
        "<tool_call>\n{\"name\": \"",
        call.name,
        "\", \"arguments\": ",
        call.arguments,
        "}\n</tool_call>"
      ]
    end)
  end

  # -- generation prompt ----------------------------------------------------

  defp generation_prompt(opts) do
    if Keyword.get(opts, :add_generation_prompt, true) do
      thinking = Keyword.get(opts, :thinking, true)

      [
        @im_start,
        "assistant\n",
        if(thinking, do: [], else: "<think>\n\n</think>\n\n")
      ]
    else
      []
    end
  end

  # -- normalization ----------------------------------------------------------

  @doc """
  Everything after the last `</think>`, with leading newlines removed.

  Qwen3's template keeps reasoning out of the conversation history, so an
  assistant turn replayed with a leaked think-block renders without it.
  """
  @spec strip_reasoning(String.t()) :: String.t()
  def strip_reasoning(content) when is_binary(content) do
    content
    |> String.split("</think>")
    |> List.last()
    |> String.replace(~r/\A\n+/, "")
  end

  @doc """
  Puts one message into the shape the renderer works with: atom keys, a
  binary `:content`, and `:tool_calls` as `%{name:, arguments:}` with
  `arguments` already a JSON string.
  """
  @spec normalize(message()) :: %{
          role: String.t(),
          content: String.t(),
          tool_calls: [%{name: String.t(), arguments: String.t()}]
        }
  def normalize(message) when is_map(message) do
    %{
      role: to_string(field(message, :role) || "user"),
      content: content(field(message, :content)),
      tool_calls: message |> field(:tool_calls) |> normalize_tool_calls()
    }
  end

  defp content(text) when is_binary(text), do: text

  # The multimodal shape: keep the text parts, drop the rest.
  defp content(parts) when is_list(parts) do
    parts
    |> Enum.filter(&(is_map(&1) and field(&1, :type) == "text"))
    |> Enum.map_join("", &(field(&1, :text) || ""))
  end

  defp content(_other), do: ""

  defp normalize_tool_calls(calls) when is_list(calls) do
    calls
    |> Enum.map(&normalize_tool_call/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_tool_calls(_calls), do: []

  defp normalize_tool_call(call) when is_map(call) do
    function = field(call, :function) || call

    case field(function, :name) do
      name when is_binary(name) ->
        %{name: name, arguments: encode_arguments(field(function, :arguments))}

      _other ->
        nil
    end
  end

  defp normalize_tool_call(_call), do: nil

  # The template writes a string argument straight through and serializes
  # anything else. The editor replays calls with arguments already encoded.
  defp encode_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> "{}"
      trimmed -> trimmed
    end
  end

  defp encode_arguments(arguments) when is_map(arguments), do: Jason.encode!(arguments)
  defp encode_arguments(_arguments), do: "{}"

  defp field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp field(_map, _key), do: nil
end
