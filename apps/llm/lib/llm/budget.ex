defmodule Llm.Budget do
  @moduledoc """
  Pure prompt-size budgeting derived from the active model profile.

  Everything is measured in characters because that is what callers slice.
  Source code averages roughly 3-4 characters per token, so `@chars_per_token`
  stays on the conservative side: overshooting the context window makes
  llama-server reject the whole request, undershooting only trims context.

  Config keys read from `:llm` (all optional):

    * `:context_size` - the llama-server `--ctx-size`
    * `:max_tokens` - output tokens to reserve when the caller passes none
    * `:prompt_overhead_tokens` - system rules + tool schemas (default 3_000)
    * `:tool_result_max_chars` - explicit cap for one tool result

  ## Whole-request measurement

  `request_tokens/3` measures everything llama-server will see: every
  message's content, assistant tool calls, tool results, the tool schemas and
  an allowance for the chat template's role markers. Content is counted with
  the counter you pass (`Llm.TokenCount.count/1` gives exact counts from
  llama-server's `/tokenize`); the template allowance is always an estimate.
  `context_budget/1` is the number it must stay under.
  """

  @chars_per_token 3
  @default_context_size 32_768
  @default_max_tokens 4_096
  @default_overhead_tokens 3_000
  @min_prompt_chars 4_000
  @min_tool_result_chars 2_000

  # Qwen's template wraps each message in `<|im_start|>role\n ... <|im_end|>\n`
  # (about 5 tokens); 8 leaves room for tool-call wrappers.
  @message_overhead_tokens 8
  # Instructions the template puts around the tool schemas.
  @tools_overhead_tokens 200
  @request_overhead_tokens 32
  # Estimates are inflated by 11/10; exact counts are not. Integer math keeps
  # the result exact (300 characters is 110 tokens, not 111).
  @estimate_margin_num 11
  @estimate_margin_den 10
  # Share of the first request's room kept free for tool rounds (2/5).
  @tool_round_share_num 2
  @tool_round_share_den 5
  # Kept free below the context size, beyond the reserved output.
  @min_safety_tokens 256

  @type counter :: (String.t() -> non_neg_integer())

  @doc """
  Conservative token estimate for text: 3 characters per token plus 10%.
  Source code and English both average more than 3 characters per token.
  Text that is not valid UTF-8 is measured in bytes instead of raising.
  """
  @spec estimate_tokens(String.t()) :: non_neg_integer()
  def estimate_tokens(text) when is_binary(text) do
    divisor = @chars_per_token * @estimate_margin_den
    length = if String.valid?(text), do: String.length(text), else: byte_size(text)
    div(length * @estimate_margin_num + divisor - 1, divisor)
  end

  @doc """
  Tokens the prompt may use: the context size minus the reserved output and
  a safety margin (2% of the window, at least 256 tokens).

  Options: `:context_size`, `:max_tokens` (the request's own output limit,
  never more than half the window). Missing options fall back to config.
  """
  @spec context_budget(keyword()) :: pos_integer()
  def context_budget(opts \\ []) do
    context = option(opts, :context_size, :context_size, @default_context_size)
    output = option(opts, :max_tokens, :max_tokens, @default_max_tokens)
    reserved = min(output, div(context, 2))
    safety = max(div(context, 50), @min_safety_tokens)

    max(context - reserved - safety, 1)
  end

  @doc """
  Tokens a chat request will occupy: message contents, assistant tool calls,
  tool schemas, plus template allowances. `:counter` counts content tokens
  (default `estimate_tokens/1`).
  """
  @spec request_tokens([map()], [map()], keyword()) :: non_neg_integer()
  def request_tokens(messages, tools \\ [], opts \\ [])
      when is_list(messages) and is_list(tools) do
    counter = Keyword.get(opts, :counter, &estimate_tokens/1)

    @request_overhead_tokens + tools_tokens(tools, counter: counter) +
      Enum.reduce(messages, 0, fn message, acc -> acc + message_tokens(message, counter) end)
  end

  @doc "Tokens one chat message occupies, template allowance included."
  @spec message_tokens(map(), counter()) :: non_neg_integer()
  def message_tokens(message, counter \\ &estimate_tokens/1) when is_map(message) do
    content =
      case field(message, :content) do
        text when is_binary(text) ->
          counter.(text)

        parts when is_list(parts) ->
          Enum.sum_by(parts, fn part ->
            case field(part, :type) do
              "text" -> counter.(field(part, :text) || "")
              "image_url" -> Llm.Vision.image_tokens()
              _ -> 0
            end
          end)

        _none ->
          0
      end

    tool_calls =
      case field(message, :tool_calls) do
        [_ | _] = calls -> counter.(Jason.encode!(calls))
        _none -> 0
      end

    @message_overhead_tokens + content + tool_calls
  end

  @doc """
  Splits `available` characters between parts of a prompt. Each part asks
  for `{wanted, share}`: it first gets up to `share` of the total (and never
  more than it wants); room a part leaves unused then goes to the parts
  still short, in the order given.
  """
  @spec allocate(non_neg_integer(), keyword({non_neg_integer(), number()})) ::
          keyword(non_neg_integer())
  def allocate(available, parts) when is_integer(available) and is_list(parts) do
    available = max(available, 0)

    first =
      Enum.map(parts, fn {name, {wanted, share}} ->
        {name, min(wanted, floor(available * share))}
      end)

    leftover = available - Enum.reduce(first, 0, fn {_name, given}, acc -> acc + given end)

    {result, _left} =
      Enum.map_reduce(first, leftover, fn {name, given}, left ->
        {wanted, _share} = Keyword.fetch!(parts, name)
        extra = min(max(wanted - given, 0), left)
        {{name, given + extra}, left - extra}
      end)

    result
  end

  @doc """
  Splits the first request of a tool-loop turn between conversation history,
  open editor buffers and retrieved snippets, in characters.

  Two fifths of `prompt_chars` stay free for tool rounds. `fixed_chars` (the
  system message, the question and the section headers) comes out of the
  rest, and what remains is shared 10/42/16/10/22 between history, buffers,
  related context, recalled memory and snippets. `wanted` gives each part's
  size if it got everything it asks for; room a part does not need goes to
  the others.

  Related context and recalled memory are weighted here rather than counted
  in `fixed_chars`, because neither was asked for: one is discovered by a
  heuristic, the other by a term-overlap search of past runs. Counted as
  fixed, each of them shrank the buffer holding the file the user actually
  named -- so on a small window that file arrived as a stub and the model
  re-read it through the tool loop, paying for it twice. What the user named
  outranks what something guessed at.
  """
  @spec first_request_allocation(pos_integer(), non_neg_integer(), keyword(non_neg_integer())) ::
          keyword(non_neg_integer())
  def first_request_allocation(prompt_chars, fixed_chars, wanted)
      when is_integer(prompt_chars) and is_integer(fixed_chars) and is_list(wanted) do
    available =
      div(prompt_chars * (@tool_round_share_den - @tool_round_share_num), @tool_round_share_den) -
        fixed_chars

    allocate(available,
      history: {Keyword.get(wanted, :history, 0), 0.10},
      buffers: {Keyword.get(wanted, :buffers, 0), 0.42},
      related: {Keyword.get(wanted, :related, 0), 0.16},
      memory: {Keyword.get(wanted, :memory, 0), 0.10},
      snippets: {Keyword.get(wanted, :snippets, 0), 0.22}
    )
  end

  @doc """
  Characters available for variable prompt content (open buffers, retrieved
  files, tool results) after reserving room for the answer and fixed overhead.

  Options: `:context_size`, `:max_tokens`, `:overhead_tokens`. Missing options
  fall back to `:llm` config.
  """
  @spec prompt_char_budget(keyword()) :: pos_integer()
  def prompt_char_budget(opts \\ []) do
    context = option(opts, :context_size, :context_size, @default_context_size)
    output = option(opts, :max_tokens, :max_tokens, @default_max_tokens)

    # `:overhead_tokens` replaces the baseline; `:extra_overhead_tokens` adds
    # to it. A caller reserving room for something the baseline does not cover
    # (a projector, the tool schemas) wants to add, not replace: replacing it
    # with a smaller number hands the prompt MORE room than a plain turn gets.
    overhead =
      option(opts, :overhead_tokens, :prompt_overhead_tokens, @default_overhead_tokens) +
        Keyword.get(opts, :extra_overhead_tokens, 0)

    # A huge configured n_predict (e.g. 16k on a 49k window) must not starve
    # the prompt, so never reserve more than half the window for output.
    reserved = min(output, div(context, 2))

    max((context - reserved - overhead) * @chars_per_token, @min_prompt_chars)
  end

  @doc """
  Maximum characters for a single tool result fed back to the model.
  Defaults to a third of the prompt budget so a few tool rounds still fit.

  Pass `:tools` so the schemas sent with every request are priced in. Without
  it the cap is measured against a budget the schemas have already spent: on a
  small window that sizes one result larger than the whole remaining prompt,
  and the loop goes over budget on its first tool call.
  """
  @spec tool_result_char_limit(keyword()) :: pos_integer()
  def tool_result_char_limit(opts \\ []) do
    case Application.get_env(:llm, :tool_result_max_chars) do
      limit when is_integer(limit) and limit > 0 ->
        limit

      _other ->
        opts
        |> reserve_tool_schemas()
        |> prompt_char_budget()
        |> div(3)
        |> max(@min_tool_result_chars)
    end
  end

  @doc """
  Whether `tools` take enough of `budget` that their schemas should be
  compacted before sending.

  Past a third of the window the schemas crowd out the content the tools exist
  to find. `Llm.ToolRouter.compact_schemas/1` is the other half of this.
  """
  @spec schemas_crowd?([map()], pos_integer()) :: boolean()
  def schemas_crowd?(tools, budget) when is_list(tools) and is_integer(budget) do
    tools_tokens(tools) * 3 > budget
  end

  @doc """
  Tokens the tool schemas occupy in every request, including the template's
  own allowance for them. Zero when there are no tools.
  """
  @spec tools_tokens([map()], keyword()) :: non_neg_integer()
  def tools_tokens(tools, opts \\ []) when is_list(tools) do
    case tools do
      [] ->
        0

      tools ->
        counter = Keyword.get(opts, :counter, &estimate_tokens/1)
        @tools_overhead_tokens + counter.(Jason.encode!(tools))
    end
  end

  defp reserve_tool_schemas(opts) do
    case tools_tokens(Keyword.get(opts, :tools, [])) do
      0 ->
        Keyword.delete(opts, :tools)

      tokens ->
        opts
        |> Keyword.delete(:tools)
        |> Keyword.update(:extra_overhead_tokens, tokens, &(&1 + tokens))
    end
  end

  @doc """
  Truncates `text` to `max_chars`, appending a marker that tells the model
  the content was cut so it can request a narrower read.
  """
  @spec truncate(String.t(), pos_integer()) :: String.t()
  def truncate(text, max_chars)
      when is_binary(text) and is_integer(max_chars) and max_chars > 0 do
    length = String.length(text)

    if length > max_chars do
      String.slice(text, 0, max_chars) <>
        "\n\n[truncated #{length - max_chars} of #{length} characters to fit the model's " <>
        "context window; search for the specific part you need instead of reading it all]"
    else
      text
    end
  end

  defp field(message, key), do: Map.get(message, key) || Map.get(message, Atom.to_string(key))

  defp option(opts, key, config_key, default) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value > 0 ->
        value

      _other ->
        case Llm.Venice.setting(config_key, Application.get_env(:llm, config_key)) do
          value when is_integer(value) and value > 0 -> value
          _other -> default
        end
    end
  end
end
