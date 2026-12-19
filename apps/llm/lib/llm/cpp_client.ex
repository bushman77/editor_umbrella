defmodule Llm.CppClient do
  @moduledoc """
  `Llm.Client`-compatible backend that runs the model in-process through
  `LlamaCppEx` NIFs instead of talking HTTP to a `llama-server` process.

  Drops into the seam `Llm.ToolLoop` already has:

      Llm.ToolLoop.run(messages, client: Llm.CppClient)

  ## Why the translation is not a pass-through

  LlamaCppEx names several options differently from the OpenAI wire format
  this project speaks, and each mismatch fails *silently* by falling back to
  a library default rather than raising:

    * `:temperature` is `:temp` there. Passing the wrong key leaves sampling
      at its 0.8 default.
    * `:presence_penalty` / `:frequency_penalty` / `:repeat_penalty` are
      `:penalty_present` / `:penalty_freq` / `:penalty_repeat`.
    * `:n_ctx` defaults to 2048. A profile with a 32k window would quietly
      truncate every request to 2k unless the context size is passed.
    * `:tool_choice` takes atoms (`:auto`, `:none`, `:required`), where the
      HTTP client normalizes to strings.

  So the mapping lives in `translate_opts/2` as a pure function, tested
  directly, rather than inline at the call site.

  ## Known gaps against the HTTP backend

    * **Vision.** LlamaCppEx does not link libmtmd, so image content is not
      supported. Profiles with an `mmproj` must stay on `Llm.Client`.
    * **Stop sequences.** `:stop` is not part of the documented option set,
      so `Llm.ModelOutput.loop_stop_sequences/0` cannot be pushed down to the
      sampler. `Llm.ModelOutput.collapse_repetition/1` still cleans loops up
      after the fact, but generation will not be cut short at the stop string.
    * **Tools with constrained output.** Tools cannot be combined with
      `:grammar` or `:json_schema` unless `tool_choice: :none`; doing so
      raises. `translate_opts/2` drops the constraint and records it in
      `:warnings` rather than letting the call blow up mid-round.
  """

  require Logger

  # Absent unless LLM_CPP_BACKEND=1 at deps.get time.
  @compile {:no_warn_undefined, LlamaCppEx}

  @behaviour Llm.ClientBehaviour

  # editor option -> LlamaCppEx option
  @sampling_map %{
    temperature: :temp,
    top_p: :top_p,
    top_k: :top_k,
    min_p: :min_p,
    presence_penalty: :penalty_present,
    frequency_penalty: :penalty_freq,
    repeat_penalty: :penalty_repeat,
    seed: :seed
  }

  @doc """
  Same contract as `Llm.Client.chat_completion/2`: a map with `:content`,
  `:finish_reason`, `:tool_calls`, `:message` and `:raw`.
  """
  @impl true
  @spec chat_completion([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def chat_completion(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    with {:ok, model} <- Llm.CppModel.handle(),
         {:ok, completion} <- generate(model, messages, opts) do
      completion
      |> to_response_body(messages)
      |> Llm.Client.parse_completion_body()
    end
  end

  @impl true
  @spec chat([map()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def chat(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    with {:ok, completion} <- chat_completion(messages, opts) do
      case completion do
        %{content: content} when is_binary(content) -> {:ok, content}
        _other -> {:error, :missing_response_content}
      end
    end
  end

  defp generate(model, messages, opts) do
    {translated, warnings} = translate_opts(opts, context_size())
    # Per-round, not per-conversation: the tool loop sends the same options
    # every round, so warning here would repeat the same line a dozen times.
    # The standing capability gaps are logged once by Llm.CppModel on load.
    Enum.each(warnings, &Logger.debug("Llm.CppClient: #{&1}"))

    LlamaCppEx.chat_completion(model, normalize_messages(messages), translated)
  rescue
    error -> {:error, error}
  end

  # ---------------------------------------------------------------------------
  # Pure translation
  # ---------------------------------------------------------------------------

  @doc """
  Maps this project's OpenAI-shaped options onto LlamaCppEx's option names.

  Returns `{opts, warnings}`. Warnings name anything dropped, so a silent
  capability gap shows up in the log instead of as a worse answer.
  """
  @spec translate_opts(keyword(), pos_integer()) :: {keyword(), [String.t()]}
  def translate_opts(opts, context_size) do
    sampling =
      Enum.reduce(@sampling_map, [], fn {from, to}, acc ->
        case sampling_value(opts, from) do
          nil -> acc
          value -> [{to, value} | acc]
        end
      end)

    base =
      [
        max_tokens: Keyword.get(opts, :max_tokens) || Llm.Client.default_max_tokens(),
        n_ctx: context_size
      ] ++ sampling

    {base, warnings} = put_tools(base, opts)
    {base, warnings} = put_constraint(base, opts, warnings)

    warnings =
      case Keyword.get(opts, :stop) do
        [_ | _] -> ["stop sequences are not supported by this backend" | warnings]
        _other -> warnings
      end

    {base, Enum.reverse(warnings)}
  end

  defp sampling_value(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> if key in Llm.Sampling.keys(), do: Llm.Sampling.value(key)
    end
  end

  defp put_tools(base, opts) do
    case Keyword.get(opts, :tools) do
      [_ | _] = tools ->
        {base ++
           [
             tools: tools,
             tool_choice: tool_choice(Keyword.get(opts, :tool_choice)),
             parallel_tool_calls: false
           ], []}

      _other ->
        {base, []}
    end
  end

  # Tools plus a grammar raises in LlamaCppEx unless tool_choice is :none.
  # A dropped constraint is recoverable; a raise mid tool round is not.
  defp put_constraint(base, opts, warnings) do
    schema = json_schema(Keyword.get(opts, :response_format))

    cond do
      is_nil(schema) ->
        {base, warnings}

      Keyword.get(base, :tools) != nil and Keyword.get(base, :tool_choice) != :none ->
        {base,
         ["response_format dropped: cannot constrain output while tools are enabled" | warnings]}

      true ->
        {base ++ [json_schema: schema], warnings}
    end
  end

  defp json_schema(%{"type" => "json_schema", "json_schema" => %{"schema" => schema}}), do: schema
  defp json_schema(%{type: "json_schema", json_schema: %{schema: schema}}), do: schema
  defp json_schema(_other), do: nil

  defp tool_choice(choice) when choice in [:auto, :none, :required], do: choice
  defp tool_choice("auto"), do: :auto
  defp tool_choice("none"), do: :none
  defp tool_choice("required"), do: :required
  defp tool_choice(%{} = named), do: named
  defp tool_choice(_other), do: :auto

  # Messages reach us with either atom or string keys depending on whether they
  # were built here or replayed from a previous assistant turn.
  @doc false
  @spec normalize_messages([map()]) :: [map()]
  def normalize_messages(messages) do
    Enum.map(messages, fn message ->
      Map.new(message, fn
        {key, value} when is_atom(key) -> {Atom.to_string(key), value}
        {key, value} -> {key, value}
      end)
    end)
  end

  @doc """
  Rebuilds the `llama-server` response body from a `LlamaCppEx.ChatCompletion`
  so both backends share one parser, and so `Llm.ToolLoop`'s usage logging,
  which reads `raw["usage"]["prompt_tokens"]`, keeps working.
  """
  @spec to_response_body(map(), [map()]) :: map()
  def to_response_body(completion, _messages) do
    choice = completion |> Map.get(:choices, []) |> List.first() || %{}
    message = Map.get(choice, :message, %{})

    %{
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => Map.get(choice, :finish_reason),
          "message" =>
            %{
              "role" => Map.get(message, :role, "assistant"),
              "content" => Map.get(message, :content)
            }
            |> put_present("tool_calls", encode_tool_calls(Map.get(message, :tool_calls)))
            |> put_present("reasoning_content", Map.get(message, :reasoning_content))
        }
      ],
      "usage" => usage(Map.get(completion, :usage))
    }
  end

  defp usage(%{} = usage) do
    %{
      "prompt_tokens" => Map.get(usage, :prompt_tokens),
      "completion_tokens" => Map.get(usage, :completion_tokens),
      "total_tokens" => Map.get(usage, :total_tokens)
    }
  end

  defp usage(_other), do: %{}

  # Back to the wire shape so Llm.Client's normalizer handles them unchanged.
  defp encode_tool_calls(tool_calls) when is_list(tool_calls) do
    Enum.map(tool_calls, fn call ->
      function = Map.get(call, :function, %{})

      %{
        "id" => Map.get(call, :id),
        "type" => Map.get(call, :type) || "function",
        "function" => %{
          "name" => Map.get(function, :name),
          "arguments" => Map.get(function, :arguments)
        }
      }
    end)
  end

  defp encode_tool_calls(_tool_calls), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp context_size do
    Application.get_env(:llm, :context_size, 32_768)
  end
end
