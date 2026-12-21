import Config

# -----------------------------------------------------------------------------
# Local Axon/Bumblebee inference server (apps/llm_server)
# -----------------------------------------------------------------------------
#
# A drop-in replacement for llama.cpp's `llama-server`: same OpenAI-compatible
# API on the same 127.0.0.1:8000, served by Bumblebee (Axon) on EXLA instead.
# The editor's `Llm.Client` does not know the difference.
#
# Pick the backend with one environment variable:
#
#     LLM_BACKEND=llamacpp mix phx.server   # default -- nothing changes
#     LLM_BACKEND=axon     mix phx.server   # this app serves instead
#
# The Nx/EXLA/Bumblebee stack is opt-in at fetch time too, because it drags in
# a ~200 MB XLA archive nothing else needs:
#
#     LLM_BACKEND=axon mix deps.get
#
# Imported after llama.exs so the `:llm` overrides at the bottom win.
# -----------------------------------------------------------------------------

backend =
  case System.get_env("LLM_BACKEND", "llamacpp") do
    "axon" ->
      :axon

    "llamacpp" ->
      # Leaves config/llama.exs alone, so `backend: :cpp` still selects the
      # in-process NIF backend for anyone using it.
      nil

    other ->
      raise "Unknown LLM_BACKEND #{inspect(other)}. Available: axon, llamacpp"
  end

# Compiled sequence length. EXLA needs static shapes, so this is the hard
# ceiling on prompt size: a longer request is refused, never truncated.
# Longer windows cost VRAM and compile time; 8,192 fits Qwen3-4B at bf16
# alongside the editor's grounded context packs on a 6 GB card with room to
# spare for the answer.
sequence_length = String.to_integer(System.get_env("LLM_SERVER_SEQUENCE_LENGTH", "8192"))
max_new_tokens = String.to_integer(System.get_env("LLM_SERVER_MAX_NEW_TOKENS", "3072"))

config :llm_server,
  # A Hugging Face repo id, or a local directory holding a converted
  # checkpoint (anything with a path separator or a leading ~ is a path).
  # Qwen3 loads through Bumblebee's :qwen2 architecture.
  model: System.get_env("LLM_SERVER_MODEL", "Qwen/Qwen3-4B"),
  dtype: :bf16,
  sequence_length: sequence_length,
  max_new_tokens: max_new_tokens,
  # Qwen3's thinking soft switch. On by default, as in the stock template;
  # a request may still override it with
  # `chat_template_kwargs: {"enable_thinking": false}`.
  thinking: true,
  host: "127.0.0.1",
  port: 8000,
  batch_timeout_ms: 100

if backend == :axon do
  config :llm,
    backend: :axon,
    # Llm.Budget derives the prompt budget from these. They must match what
    # the serving actually compiled, or the tool loop will happily build a
    # prompt the server has to refuse.
    context_size: sequence_length,
    max_tokens: max_new_tokens
end
