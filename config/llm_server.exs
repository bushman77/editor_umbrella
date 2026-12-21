import Config

# -----------------------------------------------------------------------------
# Local Axon/Bumblebee inference server (apps/llm_server)
# -----------------------------------------------------------------------------
#
# A drop-in replacement for llama.cpp's `llama-server`: same OpenAI-compatible
# API on the same 127.0.0.1:8000, served by Bumblebee (Axon) on EXLA instead.
# The editor's `Llm.Client` does not know the difference.
#
# On this branch the Axon backend is the default: `mix phx.server` serves from
# `apps/llm_server`, with no environment variable to remember. `LLM_BACKEND`
# only overrides it, the same way `LLM_PROFILE` overrides the default profile
# in llama.exs:
#
#     mix phx.server                        # Axon -- the default here
#     LLM_BACKEND=llamacpp mix phx.server   # back to llama-server, to compare
#
# (Flip @default_backend below before merging to main if main should keep
# llama.cpp as its default.)
#
# Imported after llama.exs so the `:llm` overrides at the bottom win.
# -----------------------------------------------------------------------------

default_backend = "axon"

backend =
  case System.get_env("LLM_BACKEND", default_backend) do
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
# ceiling on prompt size: a longer request is refused, never truncated. Longer
# windows cost VRAM and compile time. 4,096 is chosen to boot on this repo's
# stated target (RTX 3060, 6 GB), not because it is generous -- Llm.Budget
# derives the prompt budget from it, so it leaves roughly 1,800 tokens for the
# context pack. Raise it on a bigger card; see the README's VRAM section.
sequence_length = String.to_integer(System.get_env("LLM_SERVER_SEQUENCE_LENGTH", "4096"))
max_new_tokens = String.to_integer(System.get_env("LLM_SERVER_MAX_NEW_TOKENS", "3072"))

config :llm_server,
  # A Hugging Face repo id, or a local directory holding a converted
  # checkpoint (anything with a path separator or a leading ~ is a path).
  #
  # 1.7B rather than 4B: this backend has no quantization, so 4B at bf16 is
  # ~8 GB of weights before activations and cannot load on a 6 GB card. The
  # 4B belongs on the llama.cpp backend, where Q5_K_M puts it at ~2.8 GB --
  # see the `qwen3-4b` profile in llama.exs. Drop to Qwen/Qwen3-0.6B if 1.7B
  # will not fit; raise it on a bigger card.
  model: System.get_env("LLM_SERVER_MODEL", "Qwen/Qwen3-1.7B"),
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

# Not in :test. The existing suite -- apps/llm's llama-server lifecycle tests
# and apps/editor_web's request tests against a stubbed server -- is written
# for the llama.cpp backend, and silently pointing it at Axon would test
# neither properly: `Llm.AxonServer` would health-check a stub that has no
# /health, and the `:llm` context_size/max_tokens below would override the
# profile values those tests assert on. The Axon paths have their own cover:
# apps/llm_server's suite against a scripted serving, and
# Llm.AxonBackendTest, which sets `backend: :axon` per test.
if backend == :axon and config_env() != :test do
  config :llm,
    backend: :axon,
    # Llm.Budget derives the prompt budget from these. They must match what
    # the serving actually compiled, or the tool loop will happily build a
    # prompt the server has to refuse.
    context_size: sequence_length,
    max_tokens: max_new_tokens
end
