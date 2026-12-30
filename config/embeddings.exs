import Config

# -----------------------------------------------------------------------------
# Local embedding model configuration
# -----------------------------------------------------------------------------
#
# This file owns all local embedding runtime configuration for editor_umbrella.
# The embedding llama-server is started eager and monitored by
# Llm.Application -> Llm.EmbeddingsServer.
#
# Two flags control behavior:
#
#   enabled      — whether Llm.Embeddings.embed/2 attempts calls at all.
#                  Set to false to disable the client path entirely.
#
#   start_server — whether Llm.EmbeddingsServer spawns the OS process.
#                  Set to false in test/CI to run the client path with
#                  mocks without launching a real llama-server.
#
# Override at boot:
#
#     LLM_EMBEDDINGS=0 mix phx.server              # disable client
#     LLM_EMBEDDINGS_START_SERVER=0 mix phx.server # keep client, no process
#
# Hardware target: RTX 3060 6 GB + 16 GB system RAM.
# jina-embeddings-v2-base-code at Q8_0 is ~173 MB; 0 GPU layers keeps it
# off the GPU so it never competes with the chat model for VRAM.
# -----------------------------------------------------------------------------

# config/embeddings.exs
config :llm, :embeddings,
  enabled: System.get_env("LLM_EMBEDDINGS", "1") in ["1", "true"],
  start_server: System.get_env("LLM_EMBEDDINGS_START_SERVER", "1") in ["1", "true"],
  provider: System.get_env("LLM_EMBEDDING_PROVIDER", "llama_cpp"),
  host: System.get_env("LLM_EMBEDDING_HOST", "127.0.0.1"),
  port: String.to_integer(System.get_env("LLM_EMBEDDING_PORT", "8091")),
  model: System.get_env("LLM_EMBEDDING_MODEL", "jina-embeddings-v2-base-code"),
  model_path:
    System.get_env(
      "LLM_EMBEDDING_MODEL_PATH",
      "~/models/embeddings/jina-embeddings-v2-base-code-q8_0.gguf"
    ),
  llama_dir: System.get_env("LLM_EMBEDDING_LLAMA_DIR", "~/llama.cpp"),
  llama_server_path: System.get_env("LLM_EMBEDDING_LLAMA_SERVER_PATH", "build/bin/llama-server"),
  dimensions: String.to_integer(System.get_env("LLM_EMBEDDING_DIMENSIONS", "768")),
  threads: String.to_integer(System.get_env("LLM_EMBEDDING_THREADS", "4")),
  gpu_layers: String.to_integer(System.get_env("LLM_EMBEDDING_GPU_LAYERS", "0")),
  context_size: String.to_integer(System.get_env("LLM_EMBEDDING_CONTEXT_SIZE", "2048")),
  ubatch: String.to_integer(System.get_env("LLM_EMBEDDING_UBATCH", "2048")),
  pooling: System.get_env("LLM_EMBEDDING_POOLING", "mean"),
  extra_args: [],
  concurrency: String.to_integer(System.get_env("LLM_EMBEDDING_CONCURRENCY", "2")),
  batch_size: String.to_integer(System.get_env("LLM_EMBEDDING_BATCH_SIZE", "16")),
  timeout: String.to_integer(System.get_env("LLM_EMBEDDING_TIMEOUT", "30000")),
  startup_wait_ms: 30_000,
  poll_interval_ms: 500,
  tcp_connect_timeout_ms: 1_000
