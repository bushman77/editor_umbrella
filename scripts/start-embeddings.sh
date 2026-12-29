#!/usr/bin/env bash
set -euo pipefail

model="${LLM_EMBEDDING_MODEL_PATH:-$HOME/models/embeddings/jina-embeddings-v2-base-code-q8_0.gguf}"
binary="${LLAMA_SERVER_BIN:-$HOME/llama.cpp/build/bin/llama-server}"
host="${LLM_EMBEDDING_HOST:-127.0.0.1}"
port="${LLM_EMBEDDING_PORT:-8091}"
alias_name="${LLM_EMBEDDING_MODEL:-jina-embeddings-v2-base-code}"
threads="${LLM_EMBEDDING_THREADS:-4}"
gpu_layers="${LLM_EMBEDDING_GPU_LAYERS:-0}"
context="${LLM_EMBEDDING_CONTEXT_SIZE:-2048}"

if [[ ! -x "$binary" ]]; then
  echo "llama-server executable not found: $binary" >&2
  exit 1
fi
if [[ ! -r "$model" ]]; then
  echo "Embedding model not found: $model" >&2
  echo "Download the model described in docs/symbrella-embeddings.md" >&2
  exit 1
fi
if curl --silent --show-error --max-time 1 "http://$host:$port/health" >/dev/null 2>&1; then
  props="$(curl --silent --show-error --max-time 2 "http://$host:$port/props" || true)"
  probe="$(curl --silent --show-error --max-time 10 "http://$host:$port/v1/embeddings" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$alias_name\",\"input\":[\"embedding health probe\"]}" || true)"
  if [[ "$props" == *"$alias_name"* ]] && python3 -c 'import json,sys; x=json.load(sys.stdin); assert x["data"] and len(x["data"][0]["embedding"]) > 0' <<<"$probe" 2>/dev/null; then
    echo "Verified embedding server already active at $host:$port ($alias_name)."
    exit 0
  fi
  echo "Port $port is occupied by an unverified service; leaving it untouched." >&2
  exit 1
fi

exec "$binary" -m "$model" --alias "$alias_name" --embedding --pooling mean \
  -ngl "$gpu_layers" -t "$threads" -c "$context" --host "$host" --port "$port"
