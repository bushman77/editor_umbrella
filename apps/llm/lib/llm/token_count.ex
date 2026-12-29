defmodule Llm.TokenCount do
  @moduledoc """
  Exact token counts from llama-server's `/tokenize` endpoint, cached by
  model profile and content hash, with `Llm.Budget.estimate_tokens/1` as the fallback.

  Counting must never slow or break a request: a failed or slow `/tokenize`
  call falls back to the estimate and pauses exact counting for a minute.

  The process only owns the ETS cache. `count/1` runs in the caller and works
  (by estimating) even when this process is not started.
  """

  use GenServer

  @table :llm_token_counts
  @retry_after_ms 60_000
  @timeout_ms 2_000
  # Keeps the cache bounded; cleared whole when exceeded.
  @max_entries 20_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  @doc "Tokens in `text`: exact when llama-server can tokenize it, otherwise estimated."
  @spec count(String.t()) :: non_neg_integer()
  def count(""), do: 0

  def count(text) when is_binary(text) do
    if table?() and exact_available?() do
      key = {Llm.Profiles.current(), :crypto.hash(:sha256, text)}

      case :ets.lookup(@table, {:tokens, key}) do
        [{_key, tokens}] -> tokens
        [] -> fetch_and_cache(key, text)
      end
    else
      Llm.Budget.estimate_tokens(text)
    end
  end

  @doc "True when the last `/tokenize` attempt succeeded (or none was made yet)."
  @spec exact_available?() :: boolean()
  def exact_available? do
    Llm.backend() != :venice and table?() and
      case :ets.lookup(@table, :retry_at) do
        [{:retry_at, at}] -> System.monotonic_time(:millisecond) >= at
        [] -> true
      end
  end

  defp fetch_and_cache(key, text) do
    case tokenize(text) do
      {:ok, tokens} ->
        if :ets.info(@table, :size) > @max_entries, do: :ets.delete_all_objects(@table)
        :ets.insert(@table, {{:tokens, key}, tokens})
        tokens

      :error ->
        :ets.insert(@table, {:retry_at, System.monotonic_time(:millisecond) + @retry_after_ms})
        Llm.Budget.estimate_tokens(text)
    end
  end

  defp tokenize(text) do
    case Req.post("#{Llm.LlamaServer.base_url()}/tokenize",
           json: %{content: text},
           receive_timeout: @timeout_ms,
           connect_options: [timeout: @timeout_ms],
           retry: false
         ) do
      {:ok, %{status: 200, body: %{"tokens" => tokens}}} when is_list(tokens) ->
        {:ok, length(tokens)}

      _other ->
        :error
    end
  rescue
    _error -> :error
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
