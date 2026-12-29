# Local Symbrella embeddings

Embeddings use the local llama.cpp OpenAI-compatible endpoint. The feature is
disabled unless `LLM_EMBEDDINGS=1`; no repository text is sent to a remote
embedding provider. Keyword retrieval remains available when the endpoint is
offline.

## Install and start

The recommended model is jina-embeddings-v2-base-code Q8_0 (768 dimensions).
Keep model weights outside this repository:

```bash
mkdir -p "$HOME/models/embeddings"
curl -L --fail --output "$HOME/models/embeddings/jina-embeddings-v2-base-code-q8_0.gguf" \
  'https://huggingface.co/ggml-org/jina-embeddings-v2-base-code-Q8_0-GGUF/resolve/main/jina-embeddings-v2-base-code-q8_0.gguf'
```

The script defaults to `$HOME/llama.cpp/build/bin/llama-server`. Override it
with `LLAMA_SERVER_BIN` if the executable lives elsewhere.

```bash
scripts/start-embeddings.sh
```

It listens on `127.0.0.1:8091`, uses four CPU threads, mean pooling, a 2048
token context and zero GPU layers. If the port is occupied, the script checks
`/health` and `/props`, and exits without stopping an unverified process.
Current local llama.cpp build 1690 exposes `--embedding`, `--pooling`, `--alias`,
`--gpu-layers`, `--threads`, `--ctx-size`, `--host` and `--port`.

In another shell:

```bash
LLM_SYMBRELLA=1 LLM_EMBEDDINGS=1 scripts/start-local.sh
```

For Venice inference with local embeddings:

```bash
export VENICE_API_KEY='set-this-in-your-private-shell'
LLM_EMBEDDINGS=1 scripts/start-venice.sh
```

The Venice API key is not read or shown by the embedding client. Remote
inference can still transmit code to Venice under the existing provider policy.

## Configuration

All settings can be overridden through environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `LLM_EMBEDDINGS` | `0` | Enable semantic search |
| `LLM_EMBEDDING_PROVIDER` | `llama_cpp` | Embedding provider |
| `LLM_EMBEDDING_HOST` | `127.0.0.1` | Local server host |
| `LLM_EMBEDDING_PORT` | `8091` | Embedding port, separate from inference on 8000 |
| `LLM_EMBEDDING_MODEL` | `jina-embeddings-v2-base-code` | Server alias and request model |
| `LLM_EMBEDDING_DIMENSIONS` | `768` | Expected vector length |
| `LLM_EMBEDDING_THREADS` | `4` | CPU threads for server script |
| `LLM_EMBEDDING_GPU_LAYERS` | `0` | GPU layers for server script |
| `LLM_EMBEDDING_BATCH_SIZE` | `16` | Client-side indexing batch target |
| `LLM_EMBEDDING_CONCURRENCY` | `2` | Client-side indexing concurrency target |
| `LLM_EMBEDDING_TIMEOUT` | `30000` | HTTP request timeout in milliseconds |

all-MiniLM-L6-v2 can be used by setting its alias and `LLM_EMBEDDING_DIMENSIONS`
to the model's actual reported width (commonly 384). Never combine vectors
from different model identities or dimensions in one similarity operation.
The client rejects wrong model identities, malformed vectors, nonfinite values
and incompatible widths, and normalizes accepted vectors.

## Retrieval and limitations

`Llm.HybridSearch` combines identifier and text matches with reciprocal rank
fusion and optional semantic similarity. Exact source matches get an explicit
ranking bonus. If embeddings are disabled or fail, keyword results still
return. Candidates must come from the caller's already workspace-scoped source
index.

The current project index stores structural chunks in PostgreSQL. Persisted
vector columns, background embedding jobs, cancellation, and LiveView embedding
controls are not yet wired into the project index; the current search API is a
deterministic boundary for that integration. This release does not claim live
semantic recall or measured benchmark improvements. No benchmark answer key is
used as retrieval evidence.

## Troubleshooting

* If port 8091 is busy, inspect that listener yourself; the start script leaves
  it alone. Select a free port by setting `LLM_EMBEDDING_PORT` for both server
  and application.
* A health error `unverified_embedding_server` means `/props` did not expose a
  model identity. `wrong_embedding_model` means the alias differs from the
  configured model. Restart the intended server with `--alias` matching the
  configured name.
* `incompatible_dimensions` means the server model and configured width differ.
* To turn semantic retrieval off, unset `LLM_EMBEDDINGS` or set it to `0`.
* Q8_0 weights occupy about 165 MiB on disk. CPU model memory and indexing
  latency depend on server build, batch size, and workspace size; measure them
  on the target machine before indexing large repositories.
