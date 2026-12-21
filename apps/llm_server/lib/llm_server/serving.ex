defmodule LlmServer.Serving do
  @moduledoc """
  Owns the Bumblebee model, its tokenizer and the `Nx.Serving` process.

  Loading a Qwen3 checkpoint costs minutes and gigabytes, so it happens once,
  here, the way `Llm.CppModel` holds an in-process GGUF handle. This module
  holds the handles and runs generation; prompt building
  (`LlmServer.ChatTemplate`) and response shaping (`LlmServer.Completion`)
  belong elsewhere.

  The load runs in a task, so `status/0` keeps answering while it is in
  progress -- `/health` has to say "loading" rather than block -- and a
  missing model, a missing EXLA install or an unreachable Hugging Face repo
  is recorded as an error instead of taking the application down. That is the
  same philosophy `Llm.LlamaServer` applies to a missing executable.

  ## What EXLA fixes at compile time

  XLA needs static shapes, so `compile: [batch_size: 1, sequence_length: N]`
  bakes the window into the executable, and `Bumblebee.Text.generation/3`
  bakes the generation config in with it. Consequences:

    * A prompt longer than `sequence_length` cannot be served at all. It is
      refused with a context-overflow error instead of being truncated.
    * `temperature`, `top_p`, `top_k` and `repetition_penalty` come from
      config, not from the request. A request asking for different values
      gets the compiled ones; the first such request logs a warning.
    * `max_new_tokens` and `stop` *are* honoured per request, by ending the
      token stream early -- that needs no recompilation, and both matter to
      `Llm.ToolLoop`, which sends a smaller `max_tokens` than the compiled
      ceiling along with the loop-stop sequences from `Llm.ModelOutput`.
  """

  use GenServer

  @behaviour LlmServer.ServingBehaviour

  require Logger

  alias LlmServer.Config

  @serving_name LlmServer.Generation
  @autotune_cache_flag "--xla_gpu_per_fusion_autotune_cache_dir"
  @call_timeout 5_000

  @type state :: %{
          tokenizer: term() | nil,
          task: Task.t() | nil,
          loading?: boolean(),
          error: term() | nil,
          sampling_warned?: boolean()
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "True when Bumblebee and Nx are compiled in."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(Bumblebee) and Code.ensure_loaded?(Nx.Serving)

  @doc "The registered name of the `Nx.Serving` process."
  @spec serving_name() :: atom()
  def serving_name, do: @serving_name

  @impl LlmServer.ServingBehaviour
  @spec status() :: LlmServer.ServingBehaviour.status()
  def status do
    case Process.whereis(__MODULE__) do
      nil -> not_started_status()
      pid -> GenServer.call(pid, :status, @call_timeout)
    end
  catch
    :exit, _reason -> not_started_status()
  end

  @impl LlmServer.ServingBehaviour
  @spec token_count(String.t()) ::
          {:ok, non_neg_integer()} | {:error, LlmServer.ServingBehaviour.reason()}
  def token_count(text) when is_binary(text) do
    with {:ok, tokenizer} <- tokenizer() do
      {:ok, count_tokens(tokenizer, text)}
    end
  end

  @impl LlmServer.ServingBehaviour
  @spec run(String.t(), keyword()) ::
          {:ok, LlmServer.ServingBehaviour.completion()}
          | {:error, LlmServer.ServingBehaviour.reason()}
  def run(prompt, opts \\ []) when is_binary(prompt) and is_list(opts) do
    with {:ok, stream} <- stream(prompt, opts), do: consume(stream)
  end

  # A computation that does not fit the GPU still compiles and still reports
  # ready: XLA only discovers it cannot allocate when a request actually runs
  # it. Left alone that surfaced as an empty 500 and looked like a bug in the
  # request, so the failure is caught here and named instead.
  defp consume(stream) do
    {chunks, chunk_count} =
      Enum.reduce(stream, {[], 0}, fn chunk, {acc, count} -> {[chunk | acc], count + 1} end)

    text = chunks |> Enum.reverse() |> IO.iodata_to_binary()

    {:ok, %{text: text, completion_tokens: completion_tokens(text, chunk_count)}}
  rescue
    error -> {:error, classify(Exception.message(error))}
  catch
    :exit, reason -> {:error, classify(Exception.format_exit(reason))}
  end

  @doc """
  Turns a generation failure into a reason the router can explain.

  ## Examples

      iex> LlmServer.Serving.classify("Out of memory while trying to allocate 8.01GiB.")
      {:out_of_memory, "Out of memory while trying to allocate 8.01GiB."}

      iex> LlmServer.Serving.classify("something else went wrong")
      {:generation_failed, "something else went wrong"}
  """
  @spec classify(String.t()) :: {:out_of_memory | :generation_failed, String.t()}
  def classify(message) when is_binary(message) do
    if message =~ "Out of memory" or message =~ "RESOURCE_EXHAUSTED" do
      {:out_of_memory, message}
    else
      {:generation_failed, message}
    end
  end

  @doc """
  A lazy stream of generated text chunks, already cut off at
  `:max_new_tokens` and at any `:stop` sequence.

  `Nx.Serving`'s streaming mode sends chunks to whoever called
  `batched_run/3`, so the stream must be consumed in the calling process --
  which is what lets the router write each chunk to the socket as it arrives.
  """
  @impl LlmServer.ServingBehaviour
  @spec stream(String.t(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, LlmServer.ServingBehaviour.reason()}
  def stream(prompt, opts \\ []) when is_binary(prompt) and is_list(opts) do
    with :ok <- ensure_ready() do
      warn_about_fixed_sampling(opts)
      {:ok, bounded_stream(prompt, opts)}
    end
  end

  @doc "The loaded tokenizer, for exact token counts."
  @spec tokenizer() :: {:ok, term()} | {:error, term()}
  def tokenizer do
    case Process.whereis(__MODULE__) do
      nil -> {:error, :not_started}
      pid -> GenServer.call(pid, :tokenizer, @call_timeout)
    end
  catch
    :exit, _reason -> {:error, :not_started}
  end

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    state = %{tokenizer: nil, task: nil, loading?: true, error: nil, sampling_warned?: false}

    {:ok, state, {:continue, {:load, opts}}}
  end

  # The load runs in a task so status calls are answered while it runs. The
  # task body never raises (see load/1), so the link it creates is safe: a
  # failed load is a recorded error, not a restart loop on a missing model.
  @impl GenServer
  def handle_continue({:load, opts}, state) do
    {:noreply, %{state | task: Task.async(fn -> load(opts) end)}}
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    {:reply, status_map(state), state}
  end

  def handle_call(:tokenizer, _from, %{tokenizer: nil} = state) do
    {:reply, {:error, state.error || loading_reason(state)}, state}
  end

  def handle_call(:tokenizer, _from, %{tokenizer: tokenizer} = state) do
    {:reply, {:ok, tokenizer}, state}
  end

  # Returns whether the sampling warning has already been logged, and marks
  # it logged, so the warning happens exactly once per boot.
  def handle_call(:mark_sampling_warned, _from, state) do
    {:reply, state.sampling_warned?, %{state | sampling_warned?: true}}
  end

  @impl GenServer
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    {:noreply, apply_load_result(result, %{state | task: nil, loading?: false})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    {:noreply, fail(%{state | task: nil, loading?: false}, {:load_crashed, reason})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp apply_load_result({:ok, tokenizer}, state) do
    Logger.info("LlmServer.Serving ready: #{Config.model_id()}")

    %{state | tokenizer: tokenizer, error: nil}
  end

  defp apply_load_result({:error, reason}, state), do: fail(state, reason)

  # ---------------------------------------------------------------------------
  # Loading
  # ---------------------------------------------------------------------------

  # Runs inside the task. Returns `{:ok, tokenizer}` or `{:error, reason}`;
  # never raises, so the calling GenServer is never brought down with it.
  defp load(opts) do
    source = Keyword.get(opts, :source, Config.model_source())

    cond do
      not available?() -> {:error, :bumblebee_not_available}
      not model_present?(source) -> {:error, {:model_not_found, elem(source, 1)}}
      true -> with :ok <- start_exla(), do: do_load(source, opts)
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:load_exit, reason}}
  end

  defp model_present?({:local, path}), do: File.dir?(path)
  defp model_present?({:hf, _repo}), do: true

  # EXLA is a `runtime: false` dependency, so it is started here rather than at
  # boot. Its NIF needs a full CUDA 12.9-era stack present; when something is
  # missing the application refuses to start, and that has to be a recorded
  # status, not a crash that takes the editor with it.
  defp start_exla do
    put_xla_flags()

    case Application.ensure_all_started(:exla) do
      {:ok, _started} -> :ok
      {:error, reason} -> {:error, {:exla_unavailable, reason}}
    end
  end

  # XLA autotunes its GEMM fusions on every compile, which is a large part of
  # the wait before the serving is ready. It can keep those results between
  # boots, but only through the XLA_FLAGS environment variable -- there is no
  # Elixir config for it, and the loader-style trick of exporting it in a shell
  # is exactly what gets forgotten. Because EXLA is a `runtime: false`
  # dependency started here rather than at boot, the variable can be set from
  # inside the application, before anything has read it.
  defp put_xla_flags do
    if Config.cache_compilation?() do
      dir = Config.compilation_cache_dir()

      case File.mkdir_p(dir) do
        :ok ->
          System.put_env("XLA_FLAGS", xla_flags(System.get_env("XLA_FLAGS"), dir))

        {:error, reason} ->
          Logger.warning(
            "LlmServer.Serving could not create #{dir} (#{inspect(reason)}); " <>
              "XLA will autotune from scratch on every boot."
          )
      end
    end
  end

  @doc """
  `existing` XLA_FLAGS with the autotune cache directory added.

  Left alone when the caller already set that flag, so an explicit
  `XLA_FLAGS` in the environment always wins.

  ## Examples

      iex> LlmServer.Serving.xla_flags(nil, "/tmp/cache")
      "--xla_gpu_per_fusion_autotune_cache_dir=/tmp/cache"

      iex> LlmServer.Serving.xla_flags("--xla_gpu_autotune_level=2", "/tmp/cache")
      "--xla_gpu_autotune_level=2 --xla_gpu_per_fusion_autotune_cache_dir=/tmp/cache"

      iex> LlmServer.Serving.xla_flags("--xla_gpu_per_fusion_autotune_cache_dir=/mine", "/tmp/c")
      "--xla_gpu_per_fusion_autotune_cache_dir=/mine"
  """
  @spec xla_flags(String.t() | nil, String.t()) :: String.t()
  def xla_flags(existing, cache_dir) when is_binary(cache_dir) do
    existing = existing || ""

    if String.contains?(existing, @autotune_cache_flag) do
      existing
    else
      [existing, "#{@autotune_cache_flag}=#{cache_dir}"]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")
    end
  end

  defp do_load(source, opts) do
    sequence_length = Keyword.get(opts, :sequence_length, Config.sequence_length())
    max_new_tokens = Keyword.get(opts, :max_new_tokens, Config.max_new_tokens())

    Logger.info(
      "LlmServer.Serving loading #{inspect(source)} " <>
        "(#{Config.dtype()}, sequence_length #{sequence_length}, " <>
        "max_new_tokens #{max_new_tokens}). First run also downloads weights " <>
        "and compiles the XLA executable, which takes minutes."
    )

    with {:ok, model_info} <- load_model(source),
         {:ok, tokenizer} <- Bumblebee.load_tokenizer(source),
         {:ok, generation_config} <- Bumblebee.load_generation_config(source),
         {:ok, _pid} <-
           start_serving(model_info, tokenizer, generation_config,
             sequence_length: sequence_length,
             max_new_tokens: max_new_tokens
           ) do
      {:ok, counting_tokenizer(tokenizer)}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_load_result, other}}
    end
  end

  # No `module:` override: Bumblebee resolves `Qwen3ForCausalLM` from the
  # checkpoint to `Bumblebee.Text.Qwen3` itself. (Qwen3's *tokenizer* is the
  # one that maps to :qwen2, and Bumblebee handles that mapping too.) Naming a
  # module here would only make the load fail on anything but the exact
  # architecture guessed.
  defp load_model(source) do
    Bumblebee.load_model(source, type: Config.dtype())
  end

  defp start_serving(model_info, tokenizer, generation_config, opts) do
    generation_config =
      Bumblebee.configure(generation_config,
        max_new_tokens: Keyword.fetch!(opts, :max_new_tokens)
      )

    serving =
      Bumblebee.Text.generation(model_info, tokenizer, generation_config,
        compile: [batch_size: 1, sequence_length: Keyword.fetch!(opts, :sequence_length)],
        defn_options: [compiler: EXLA],
        stream: true
      )

    # `batch_size` is not passed again here: `Bumblebee.Text.generation/3`
    # already sets it from `compile[:batch_size]`, and `Nx.Serving.start_link/1`
    # raises if the two disagree.
    DynamicSupervisor.start_child(
      LlmServer.ServingSupervisor,
      {Nx.Serving,
       serving: serving, name: @serving_name, batch_timeout: Config.batch_timeout_ms()}
    )
  end

  # Counting an already-rendered prompt must not add a BOS the template did
  # not ask for, or every count is off by one.
  defp counting_tokenizer(tokenizer) do
    Bumblebee.configure(tokenizer, add_special_tokens: false)
  end

  defp fail(state, reason) do
    Logger.error("LlmServer.Serving could not load #{Config.model_id()}: #{inspect(reason)}")

    %{state | tokenizer: nil, error: reason}
  end

  # ---------------------------------------------------------------------------
  # Generation
  # ---------------------------------------------------------------------------

  defp ensure_ready do
    case status() do
      %{ready?: true} -> :ok
      %{loading?: true} -> {:error, :model_loading}
      %{error: reason} -> {:error, reason || :not_loaded}
    end
  end

  defp bounded_stream(prompt, opts) do
    max_new_tokens = Keyword.get(opts, :max_new_tokens) || Config.max_new_tokens()
    stops = opts |> Keyword.get(:stop, []) |> List.wrap() |> Enum.filter(&is_binary/1)

    # The third argument is the distributed preprocessing function; the
    # identity default is what a local serving wants.
    @serving_name
    |> Nx.Serving.batched_run(%{text: prompt}, &Function.identity/1)
    |> Stream.flat_map(&chunk_text/1)
    |> Stream.take(max_new_tokens)
    |> stop_at(stops)
  end

  # A streaming serving yields text chunks, plus a final `{:done, metadata}`
  # if it was built with `stream_done: true`. It is not, so that clause only
  # guards against the option being turned on later.
  defp chunk_text({:done, _metadata}), do: []
  defp chunk_text(chunk) when is_binary(chunk), do: [chunk]
  defp chunk_text(%{text: text}) when is_binary(text), do: [text]
  defp chunk_text(_other), do: []

  @doc """
  Ends a chunk stream at the first stop sequence and drops the sequence and
  everything after it, the way llama-server's `stop` does.

  A stop sequence can straddle two chunks, so text is held back until it is
  known not to begin one: the last `max_stop_length - 1` characters stay in
  the accumulator and are flushed when the stream ends. That re-chunks the
  output (the concatenation is unchanged) and delays it by a few characters,
  which is the price of never emitting half a stop sequence.

  Public so the behaviour can be asserted without a model; it is fiddly
  enough to be worth testing on its own.
  """
  @spec stop_at(Enumerable.t(), [String.t()]) :: Enumerable.t()
  def stop_at(stream, []), do: stream

  def stop_at(stream, stops) do
    window = stops |> Enum.map(&String.length/1) |> Enum.max() |> Kernel.-(1) |> max(0)

    Stream.transform(
      stream,
      fn -> {:open, ""} end,
      fn
        _chunk, :closed -> {:halt, :closed}
        chunk, {:open, pending} -> withhold(pending <> chunk, stops, window)
      end,
      &flush/1,
      fn _acc -> :ok end
    )
  end

  # Emits only what cannot still turn out to be the start of a stop sequence.
  defp withhold(pending, stops, window) do
    case Enum.find(stops, &String.contains?(pending, &1)) do
      nil ->
        length = String.length(pending)

        if length > window do
          {[String.slice(pending, 0, length - window)],
           {:open, String.slice(pending, length - window, window)}}
        else
          {[], {:open, pending}}
        end

      stop ->
        [kept, _rest] = String.split(pending, stop, parts: 2)

        {[kept], :closed}
    end
  end

  defp flush({:open, ""}), do: {[], :closed}
  defp flush({:open, pending}), do: {[pending], :closed}
  defp flush(:closed), do: {[], :closed}

  # Chunks are not tokens one-for-one, so the text is re-tokenized when a
  # tokenizer is available and the chunk count is only the fallback.
  defp completion_tokens(text, chunk_count) do
    case token_count(text) do
      {:ok, tokens} -> tokens
      {:error, _reason} -> chunk_count
    end
  end

  defp count_tokens(tokenizer, text) do
    %{"input_ids" => input_ids} = Bumblebee.apply_tokenizer(tokenizer, text)

    Nx.size(input_ids)
  end

  # Sampling is compiled in. Saying so once, on the first request that asks
  # for something else, beats a line per request or silence.
  defp warn_about_fixed_sampling(opts) do
    requested = Keyword.take(opts, [:temperature, :top_p, :top_k, :repetition_penalty])

    if requested != [] and not mark_sampling_warned() do
      Logger.warning(
        "LlmServer.Serving ignores per-request sampling #{inspect(Keyword.keys(requested))}: " <>
          "EXLA compiles the generation config into the executable. Set them in " <>
          "config :llm_server and restart to change them."
      )
    end

    :ok
  end

  defp mark_sampling_warned do
    case Process.whereis(__MODULE__) do
      nil -> true
      pid -> GenServer.call(pid, :mark_sampling_warned, @call_timeout)
    end
  catch
    :exit, _reason -> true
  end

  defp loading_reason(%{loading?: true}), do: :model_loading
  defp loading_reason(_state), do: :not_loaded

  defp not_started_status do
    %{
      ready?: false,
      loading?: false,
      error: :not_started,
      model_id: Config.model_id(),
      sequence_length: Config.sequence_length(),
      max_new_tokens: Config.max_new_tokens(),
      dtype: Config.dtype()
    }
  end

  defp status_map(state) do
    %{
      ready?: state.tokenizer != nil and state.error == nil,
      loading?: state.loading?,
      error: state.error,
      model_id: Config.model_id(),
      sequence_length: Config.sequence_length(),
      max_new_tokens: Config.max_new_tokens(),
      dtype: Config.dtype()
    }
  end
end
