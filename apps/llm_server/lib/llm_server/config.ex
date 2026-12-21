defmodule LlmServer.Config do
  @moduledoc """
  Every `:llm_server` configuration read, in one place.

  Defaults here are the ones that make the app boot on the hardware this
  repo targets (RTX 3060 6 GB + 16 GB RAM); `config/llm_server.exs` sets the
  real values and `LLM_SERVER_*` environment variables override them.

  Pure except for `Application.get_env/3`, so every value can be read from a
  test without starting the app.
  """

  @default_model "Qwen/Qwen3-4B"
  @default_dtype :bf16
  @default_sequence_length 8_192
  @default_max_new_tokens 3_072
  @default_host "127.0.0.1"
  @default_port 8_000
  @default_batch_timeout_ms 100
  @default_cache_dir "~/.cache/editor_umbrella/xla"

  @doc """
  Where the weights come from: `{:hf, repo_id}` or `{:local, path}`.

  A value containing a path separator or starting with `~` is treated as a
  local directory, anything else as a Hugging Face repo id.
  """
  @spec model_source() :: {:hf, String.t()} | {:local, String.t()}
  def model_source do
    case get(:model, @default_model) do
      {:hf, _repo} = source -> source
      {:local, path} -> {:local, Path.expand(path)}
      value when is_binary(value) -> source_from_string(value)
    end
  end

  defp source_from_string(value) do
    if String.starts_with?(value, ["~", "/", "./", "../"]) do
      {:local, Path.expand(value)}
    else
      {:hf, value}
    end
  end

  @doc "The model id reported by `/v1/models` and echoed in completions."
  @spec model_id() :: String.t()
  def model_id do
    case get(:model_id) do
      id when is_binary(id) ->
        id

      _unset ->
        case model_source() do
          {:hf, repo} -> repo
          {:local, path} -> Path.basename(path)
        end
    end
  end

  @doc "Weight precision passed to `Bumblebee.load_model/2`."
  @spec dtype() :: atom()
  def dtype, do: get(:dtype, @default_dtype)

  @doc """
  The sequence length EXLA compiles for. Every prompt must fit inside it:
  XLA needs static shapes, so this cannot grow at runtime.
  """
  @spec sequence_length() :: pos_integer()
  def sequence_length, do: get(:sequence_length, @default_sequence_length)

  @doc "Output tokens the serving is compiled to generate at most."
  @spec max_new_tokens() :: pos_integer()
  def max_new_tokens, do: get(:max_new_tokens, @default_max_new_tokens)

  @doc "Whether Qwen3's thinking soft switch is on by default."
  @spec thinking?() :: boolean()
  def thinking?, do: get(:thinking, true) == true

  @spec host() :: String.t()
  def host, do: get(:host, @default_host)

  @spec port() :: pos_integer()
  def port, do: get(:port, @default_port)

  @spec batch_timeout_ms() :: non_neg_integer()
  def batch_timeout_ms, do: get(:batch_timeout_ms, @default_batch_timeout_ms)

  @doc """
  Whether to let XLA keep its autotuning results between boots.

  Set `false` if a cached result ever looks like it is causing trouble;
  deleting `compilation_cache_dir/0` has the same effect once.
  """
  @spec cache_compilation?() :: boolean()
  def cache_compilation?, do: get(:cache_compilation, true) == true

  @doc "Where XLA's autotuning results are kept between boots."
  @spec compilation_cache_dir() :: String.t()
  def compilation_cache_dir do
    :llm_server
    |> Application.get_env(:compilation_cache_dir, @default_cache_dir)
    |> Path.expand()
  end

  @doc """
  The module the router asks for inference.

  Overridable so tests can stub a serving instead of downloading a model:

      config :llm_server, serving: LlmServer.FakeServing
  """
  @spec serving_module() :: module()
  def serving_module, do: get(:serving, LlmServer.Serving)

  @doc "Generation defaults, for logging and for `/v1/models`."
  @spec generation_opts() :: keyword()
  def generation_opts do
    [
      max_new_tokens: max_new_tokens(),
      sequence_length: sequence_length(),
      dtype: dtype()
    ]
  end

  defp get(key, default \\ nil), do: Application.get_env(:llm_server, key, default)
end
