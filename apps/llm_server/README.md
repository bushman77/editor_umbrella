# LlmServer

`apps/llm_server` serves the editor's local LLM from **Bumblebee (Axon) on
EXLA** instead of llama.cpp. It is a drop-in replacement for the
`llama-server` process that `apps/llm` manages: same OpenAI-compatible API,
same `127.0.0.1:8000`, so `Llm.Client`, `Llm.ToolLoop` and `Llm.ModelOutput`
are untouched and the editor cannot tell the difference.

## Verdict: not a practical replacement on a small card

This app works, is tested, and serves real inference. It is still **not a
drop-in replacement for llama.cpp on a 6 GB card**, and almost everything
below follows from one missing capability: **Bumblebee has no quantization.**

Weights load at `bf16`, two bytes per parameter. llama.cpp's `Q5_K_M` is
closer to 0.7. On the same RTX 3060:

| | llama.cpp backend | this backend |
| --- | --- | --- |
| Model that fits | Qwen3-4B (Q5_K_M, ~2.8 GB) | Qwen3-0.6B–1.7B (bf16) |
| Context window | 49,152 | 4,096 — 8,192 needs ~8 GiB and OOMs |
| Start-up | seconds (mmap) | minutes (download, XLA compile, autotune) |
| Prompt cache between requests | yes | no — every request re-prefills |
| Per-request sampling | yes | no — compiled into the executable |
| Vision | yes, with an `mmproj` | no |

The consequence that matters: `Llm.ToolRouter` sends 13 tool schemas every
request, so the editor needs roughly 5,900 tokens of budget, so it needs
`sequence_length: 8192`, so it needs ~8 GiB. On 6 GB those cannot all hold at
once, and **Ask LLM cannot run on this backend on this hardware** — too small a
window gives `:context_full`, a large enough one runs out of memory. Direct API
use at 4096 is fine.

Getting there also cost an evening on the native stack: the prebuilt
`xla_extension` links against a CUDA 12.9-era stack including NVSHMEM 3, whose
transports NVIDIA installs outside the default library path. That is an open
upstream issue, not something this app can fix. llama.cpp needed none of it.

**What the experiment did establish.** The port itself is sound — the Qwen3
chat template, tool-call translation, both response modes and the token
accounting all match what `Llm.Client` expects, verified against a real model.
The limits above are the stack's, not this code's.

**What would change the verdict:** a card with headroom (12 GB runs 1.7B at
8192 comfortably), a leaner tool-schema set, or quantization landing in
Bumblebee. Until one of those, llama.cpp is the better editor backend on this
hardware, and the value here is having an all-Elixir inference path with no
external process — which is an architectural property, not a performance one.

Only one of the two ever runs. **On this branch the Axon backend is the
default**, set in `config/llm_server.exs` — there is no flag to remember:

```bash
mix deps.get
mix phx.server
```

To go back to llama-server for a side-by-side comparison, override it:

```bash
LLM_BACKEND=llamacpp mix phx.server
```

That leaves `config/llama.exs` untouched, so `backend: :cpp` still selects the
in-process NIF backend for anyone using it. `LLM_BACKEND` works the same way
`LLM_PROFILE` already does here: config holds the default, the variable only
overrides it.

Before merging to main, decide whether main should keep llama.cpp as its
default and flip `default_backend` in `config/llm_server.exs` if so.

## Dependencies

Ordinary deps of this app — no conditional block, so `mix deps.get` and
`mix.lock` behave normally and `deps.unlock --unused` leaves them alone.

| Package | Why |
| --- | --- |
| `bumblebee` | Model loading, `Bumblebee.Text.Qwen3`, `Text.generation/4` |
| `nx` | Tensors and `Nx.Serving` |
| `exla` | The XLA compiler and the CUDA backend |
| `tokenizers` | Exact token counts (used through Bumblebee) |
| `bandit`, `plug`, `jason` | The HTTP surface; all three were already in the lockfile |

### EXLA / XLA install notes

EXLA downloads a prebuilt XLA archive on first compile and caches it under
`~/.cache/xla`. **The target is detected, not configured**: the `xla` package
runs `nvcc --version` and picks `cuda12` or `cuda13` on its own, falling back
to `cpu` when there is no toolkit on `PATH`.

So there is normally nothing to set. Check with:

```bash
nvcc --version                    # "release 12.x" -> cuda12 is inferred
mix run -e 'IO.inspect(EXLA.Client.get_supported_platforms())'
```

If `nvcc` is not on `PATH` (driver and runtime installed, toolkit not) the
inference fails and you get the CPU build, which works but generates at a few
tokens per second. Only then does `XLA_TARGET` need setting — it is read from
the environment by the `xla` package itself and cannot be set in config:

```bash
export XLA_TARGET=cuda12
mix deps.compile xla exla
```

Clear `~/.cache/xla` if you need to redo a download that picked the wrong
target.

### Troubleshooting: EXLA's NIF will not load

```text
Failed to load NIF library .../exla/priv/libexla:
'nvshmem_transport_ibrc.so.3: cannot open shared object file'
```

The prebuilt `xla_extension` archive ships **only** `libxla_extension.so` — no
CUDA libraries at all — and links against a whole CUDA 12.9-era stack that has
to come from your system. For `xla` 0.10.0's `cuda12` build that is, among
others:

```text
libnvrtc-builtins.so.12.9   <- pinned to CUDA 12.9, not just "CUDA 12"
libcudnn*.so.9              <- cuDNN 9
libnccl.so.2                <- NCCL 2
libnvshmem_host.so.3        <- NVSHMEM 3
nvshmem_bootstrap_uid.so.3
nvshmem_transport_ibrc.so.3
libcublas.so.12, libcufft.so.11, libcusparse.so.12, libnvJitLink.so.12
```

`nvcc` reporting CUDA 12 and the `cuda12` archive being the right pick is
therefore not enough on its own. The message names whichever library the loader
missed first, so start by listing all of them:

```sh
ldd deps/exla/cache/xla_extension/lib/libxla_extension.so | grep "not found"
```

In practice the missing one is usually an NVSHMEM transport, and the file is
already on disk — just not where the loader looks. NVIDIA's `libnvshmem3-cuda-12`
package keeps its libraries in a versioned subdirectory that is **not** on the
default search path, while a co-installed `libnvshmem3-cuda-13` package puts
its own in `/usr/lib/x86_64-linux-gnu/` with a *different* transport soname
(`...so.7` rather than `...so.3`). The loader then finds the CUDA 13 transport,
which does not match, and misses the CUDA 12 one, which does.

Check, and fix, with:

```sh
ls /usr/lib/x86_64-linux-gnu/nvshmem/12/ | grep ibrc
export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu/nvshmem/12:$LD_LIBRARY_PATH"
ldd deps/exla/cache/xla_extension/lib/libxla_extension.so | grep "not found"
```

The last line printing nothing means the NIF will load.

`LD_LIBRARY_PATH` is read by the loader when a process starts, so it cannot be
set from Elixir config and it does not survive a new terminal. To fix it once,
tell the linker about the directory instead:

```sh
echo /usr/lib/x86_64-linux-gnu/nvshmem/12 | sudo tee /etc/ld.so.conf.d/nvshmem-cuda-12.conf
sudo ldconfig
```

That covers every shell and every process, `mix precommit` included. It is safe
alongside a co-installed CUDA 13 package, whose transports carry soname 7 while
these carry soname 3, so both stay resolvable. Nothing but nvshmem lives in that
directory, so a llama.cpp build on the same system CUDA is unaffected.

Prepending that directory also stops EXLA being handed a mixed pair —
`libnvshmem_host` from the CUDA 12 build and a bootstrap plugin from the CUDA
13 one — since everything then resolves from the same set.

Until it loads, `LlmServer.Serving` records `{:exla_unavailable, reason}` and
the editor boots without it, so you will see the failure in the log and in the
settings menu rather than losing the application.

If the directory does not exist at all, install the runtime that matches the
archive's CUDA generation (`libnvshmem3-cuda-12` on Debian and Ubuntu
derivatives) rather than symlinking a newer transport under an older soname.

Failing all that, run on CPU to get the pipeline working first:

```sh
XLA_TARGET=cpu mix deps.compile xla exla --force
```

Correct, and slow enough that it is only useful for checking the plumbing.

Until EXLA loads, the editor still boots and the tests still pass: `exla` is a
`runtime: false` dependency that `LlmServer.Serving` starts itself, so a
failure is reported through `/health` and the settings menu as
`{:exla_unavailable, _}` rather than taking the application down.

## Configuration

Everything lives in `config/llm_server.exs`, with environment overrides:

| Key | Env var | Default |
| --- | --- | --- |
| `:model` | `LLM_SERVER_MODEL` | `Qwen/Qwen3-4B` |
| `:sequence_length` | `LLM_SERVER_SEQUENCE_LENGTH` | `8192` |
| `:max_new_tokens` | `LLM_SERVER_MAX_NEW_TOKENS` | `3072` |
| `:dtype` | — | `:bf16` |
| `:thinking` | — | `true` |
| `:host` / `:port` | — | `127.0.0.1` / `8000` |

`:model` takes a Hugging Face repo id, or a path to a local directory holding
a converted checkpoint (anything with a path separator or a leading `~` is
treated as a path). Bumblebee resolves `Qwen3ForCausalLM` from the checkpoint
to its own `Bumblebee.Text.Qwen3` module, so no architecture override is
needed. (Qwen3's *tokenizer* is what maps to `:qwen2`, which Bumblebee also
handles on its own.) Bumblebee 0.7 is the first release with that module,
hence the `~> 0.8` requirement.

While the Axon backend is selected, the same config file also sets `:llm`'s
`context_size` and `max_tokens` to match the serving, so `Llm.Budget` sizes
prompts against what the server actually compiled.

### Troubleshooting: CUDA_ERROR_OUT_OF_MEMORY

```text
XLA backend allocating 5479523942 bytes on device 0 for BFCAllocator
failed to allocate 5.10GiB ... CUDA_ERROR_OUT_OF_MEMORY: out of memory
```

Read the allocator dump before blaming the model. `Total size in pool` against
`memory_limit_` says how much of what EXLA asked for it actually got:

```text
Total size in pool: 871.50MiB  memory_limit_: 5.10GiB  available size: 4.25GiB
```

871 MiB of a requested 5.10 GiB means something else already holds the card —
usually a `llama-server` that is still running. Stop it; on one GPU the two
backends cannot both be resident. `nvidia-smi` shows who has the memory.

EXLA preallocates about 90% of free VRAM at client start, so it grabs whatever
is left rather than only what the model needs. To make the two coexist, cap it:

```elixir
config :exla, :clients,
  cuda: [platform: :cuda, memory_fraction: 0.5, preallocate: false]
```

That is a deliberate trade — a smaller pool means less room for XLA's
temporary buffers, so a sequence length that fit before may stop fitting.

## VRAM and the sequence-length tradeoff

There is no quantization here: Bumblebee loads `bf16` weights, so a model
costs two bytes per parameter and the only levers are the checkpoint, the
dtype and the sequence length.

Measured on an RTX 3060 (6 GB), Qwen3-0.6B at `sequence_length: 4096`:

```text
weights                          ~1.2 GB
XLA working set (rematerialized)  3.34 GiB   <- "Can't reduce memory use below..."
```

So the working set dwarfs the weights at small sizes, and both grow with the
model. Scaling the checkpoint and the window at the same time is what runs a
6 GB card out of memory. Rough guidance:

**Sequence length costs more than parameters.** The same Qwen3-0.6B, measured:

| `sequence_length` | XLA working set |
| --- | --- |
| 4096 | 3.34 GiB |
| 8192 | 7.98 GiB |

Doubling the window roughly 2.4x'd the memory, while the weights stayed at
1.2 GB. So when a request runs out of memory, lowering `:sequence_length` buys
far more than a smaller checkpoint does — which is the opposite of the first
instinct.

| Card | Workable |
| --- | --- |
| 6 GB | `Qwen/Qwen3-0.6B` or `1.7B` at 4096; **8192 does not fit at any model size** |
| 12 GB | `1.7B` at 8192 |
| 24 GB+ | `4B` at 8192 |

A computation that does not fit still *compiles* and the serving still reports
ready — XLA only discovers it cannot allocate when a request runs it. That
arrives as a 503 naming `:sequence_length`, not as a crash, but it does mean
"ready" means "loaded", not "every request will succeed".

### This backend cannot serve the editor on 6 GB

Worth stating plainly, because it is the branch's real limit rather than a bug
to fix. `Llm.ToolRouter` sends 13 tool schemas on every request, and with the
system message that needs roughly 5,900 tokens of budget, which needs
`sequence_length: 8192`, which needs ~8 GiB. On a 6 GB card those cannot all
be true at once, so Ask LLM fails with `:context_full` at 4096 and out of
memory at 8192.

Direct API use at 4096 works, and the editor works on a larger card. On 6 GB
the editor's path belongs on the llama.cpp backend, which quantizes and fits a
49k window on the same hardware.

**Qwen3-4B at bf16 does not fit 6 GB** — ~8 GB of weights before anything
else. That model belongs on the llama.cpp backend, where `Q5_K_M` puts it at
~2.8 GB; see the `qwen3-4b` profile in `config/llama.exs`. Quantization is
the thing llama.cpp has and this backend does not, and on a small card it
matters more than anything else here.

`dtype: :f16` is the same size as `bf16`, so it saves nothing; it is only
worth trying if a kernel misbehaves.

Sequence length is the other half of the tradeoff. EXLA needs static shapes,
so the window is compiled into the executable:

| `sequence_length` | Effect |
| --- | --- |
| Shorter | Less KV-cache VRAM, faster compile, smaller prompts allowed |
| Longer | More VRAM and a longer first-run compile, larger context packs |

Changing it means recompiling the executable on next boot (a few minutes).
A prompt over the limit is **refused**, not truncated — see below.

### Why the first boot is slow, and what is cached

Three separate costs, only one of which repeats:

| Cost | Repeats? |
| --- | --- |
| Downloading the checkpoint | No — cached under `~/.cache/bumblebee` |
| Building `libexla.so` | No — cached under `~/.cache/xla/exla` |
| Compiling and autotuning the generation computation | Yes, on every boot by default |

The third is most of the wait. XLA autotunes each GEMM fusion by trying
configurations and timing them, which is what produces the `ptxas` register-spill
notes and the ladder of allocation attempts in the log.

Those results can persist. `LlmServer.Serving` points XLA at
`~/.cache/editor_umbrella/xla` by setting
`--xla_gpu_per_fusion_autotune_cache_dir` before starting EXLA, so later boots
reuse them. Only autotuning is cached, not code generation, so a later boot is
quicker rather than instant, and changing the model, sequence length or EXLA
version invalidates the entries.

```elixir
config :llm_server,
  cache_compilation: false,                              # autotune from scratch
  compilation_cache_dir: "~/.cache/editor_umbrella/xla"
```

An `XLA_FLAGS` already in the environment always wins, and that build also
accepts `--xla_gpu_autotune_level=0` (skip autotuning: fastest compile, slowest
kernels) and `--xla_gpu_kernel_cache_file=...` if you want to go further.

## API

| Endpoint | Purpose |
| --- | --- |
| `POST /v1/chat/completions` | The editor's path. Streaming and non-streaming. |
| `GET /v1/models` | The one loaded model, with its compiled limits. |
| `POST /tokenize` | Exact token counts for `Llm.TokenCount`. |
| `GET /health` | 200 when the model is loaded, 503 with a reason otherwise. |

`/tokenize` is not part of llama.cpp's OpenAI surface, but `Llm.TokenCount`
posts there for exact counts and silently falls back to estimates when it is
missing. Serving it keeps `Llm.Budget`'s measurements exact here too.

Error bodies match llama-server's shape. A prompt that does not fit comes back
as `exceed_context_size_error`, which `Llm.Client` already maps to
`{:error, {:context_overflow, message}}`, so the editor reports it the same way
it reports a llama.cpp context overflow.

## Modules

| Module | Role |
| --- | --- |
| `LlmServer` | Public API: `status/0`, `ready?/0`, `model_id/0`, `base_url/0`. |
| `LlmServer.Config` | Every `:llm_server` config read, with defaults. |
| `LlmServer.ChatTemplate` | Qwen3's chat template, ported from Jinja. |
| `LlmServer.ToolCalls` | Generated text ↔ OpenAI `tool_calls`. |
| `LlmServer.Completion` | Builds the OpenAI response bodies. |
| `LlmServer.Serving` | Owns the model, tokenizer and `Nx.Serving` process. |
| `LlmServer.ServingBehaviour` | The contract the router dispatches through. |
| `LlmServer.Router` | The Plug/Bandit HTTP surface. |
| `LlmServer.Application` | Supervision tree; empty unless the backend is `:axon`. |

`ChatTemplate`, `ToolCalls` and `Completion` are pure, which is why the test
suite needs no model.

## Request flow

```text
Llm.Client.chat_completion/2
  -> POST 127.0.0.1:8000/v1/chat/completions
       -> LlmServer.ToolCalls.encode_tool/1     (tool schemas -> system turn)
       -> LlmServer.ChatTemplate.render/2       (messages -> prompt string)
       -> LlmServer.Serving.token_count/1       (prompt_tokens; refuse if too long)
       -> LlmServer.Serving.run/2               (Nx.Serving.batched_run/3)
       -> LlmServer.ToolCalls.extract/1         (text -> {content, tool_calls})
       -> LlmServer.Completion.chat_completion/1
  -> Llm.Client.parse_completion_body/1
```

Streaming follows the same path, writing each chunk as
`data: {"choices":[{"delta":{"content":...}}]}` and ending with
`data: [DONE]`.

## Decisions worth knowing

* **Leaked `<think>` blocks are left in `content`**, exactly as llama.cpp
  leaves them. `Llm.ModelOutput.strip_reasoning/1` already removes them, and
  stripping here too would diverge from the backend being replaced.
* **Malformed tool-call blocks stay in `content` as raw text.** Only
  well-formed `<tool_call>{json}</tool_call>` and `<function=...>` blocks are
  lifted out; the bare-JSON shape is deliberately left alone, because cutting a
  JSON object out of an answer *about* code would eat legitimate content.
  `Llm.ModelOutput.parse_tool_calls/1` recovers the rest downstream.
* **Thinking is on by default**, as in the stock Qwen3 template. A request may
  override it with `chat_template_kwargs: {"enable_thinking": false}`, which is
  the same key the `qwen3.6-35b` llama.cpp profile passes.
  For the `-Instruct-2507` Qwen3 variants, which have no thinking mode at all,
  set `thinking: false` in config.
* **Settings → Profile does not apply here.** Profiles in `config/llama.exs`
  describe GGUF files and llama.cpp flags, none of which this backend uses.
  Saving a profile from the menu changes `:llm` config and asks for a server
  restart that has nothing to restart (`Llm.restart_server/0` returns
  `{:error, :no_server_to_restart}`); the model served stays the one in
  `config/llm_server.exs`. Temperature and max-tool-rounds behave differently
  too: tool rounds still apply (the loop is editor-side), temperature does not
  (see limitation 5). To change the model, edit `:llm_server`'s `:model` and
  restart.
* **EXLA is started by the serving, not at boot.** It is a `runtime: false`
  dependency: its NIF needs a complete CUDA stack, and an OTP application that
  refuses to start would abort `mix test` for the whole umbrella and stop the
  editor booting. `LlmServer.Serving` calls `Application.ensure_all_started/1`
  during its load and records a failure as `{:exla_unavailable, reason}`.
* **A busy port is logged, not fatal, and starts nothing.** Bandit raises on
  `:eaddrinuse`, which would take the whole umbrella down at boot, and the
  likeliest cause is a `llama-server` started by hand on 8000.
  `LlmServer.Application` checks the port first and, when it is taken, logs
  what to do and starts no children — the loader included. With no listener
  there is no `/health` for its status to reach, so loading would spend
  minutes compiling and gigabytes of VRAM that no request could use, competing
  for that VRAM with the very process holding the port. Stop the standalone
  server and restart.
* **Status without a dependency.** `Llm.AxonServer` in `apps/llm` reads this
  app's `/health` over HTTP rather than calling it directly, so installs on
  llama.cpp never pull in Nx or XLA. It returns a status map shaped like
  `Llm.LlamaServer.status/0`, so the settings menu renders it unchanged. It
  requires the `/health` body to name a model, so a llama-server holding the
  port is reported as a foreign server rather than as a ready Axon serving.

## Known limitations

These are accepted for v1 and documented rather than solved.

1. **No cross-request prefix caching.** Bumblebee's KV cache lives inside one
   generation call, so every request re-prefills the whole prompt. llama.cpp
   reuses its prompt cache across requests, which is why the editor
   deliberately keeps the system message and tool schemas byte-identical
   between turns. Expect noticeably slower first tokens here, especially with
   a large grounded context pack; generation speed once started is comparable.
2. **Fixed compiled sequence length.** XLA needs static shapes, so the window
   cannot grow at runtime. A longer prompt is refused with a clear
   context-overflow error instead of being truncated, and `:llm`'s
   `context_size` is set to match so the tool loop does not build prompts the
   server has to reject.
3. **Single-slot serving** (`batch_size: 1`): one request at a time. That
   matches how the editor uses the model anyway.
4. **Qwen3 family only**, through `Bumblebee.Text.Qwen3`. The Ternary Bonsai
   ternary-quantized GGUF is not supported — GGUF is a llama.cpp format and
   Bumblebee does not read it.
5. **Per-request sampling is ignored.** `temperature`, `top_p`, `top_k` and
   `repetition_penalty` are compiled into the generation config, so the values
   the editor sends cannot take effect; the first request that asks for one
   logs a warning saying so. `max_tokens` and `stop` *are* honoured, by ending
   the token stream early. Set sampling in `config/llm_server.exs` and restart.
6. **Text only.** There is no projector, so image turns are refused with a 400
   naming the limitation instead of being answered as if the model had seen
   the screenshot. Use `LLM_BACKEND=llamacpp` with an `mmproj` profile for
   vision.
7. **Streaming tool calls are not deltas.** They arrive as a single message
   chunk before the final chunk. The editor only uses `stream: false`, so
   per-delta assembly would be unused code.

## Testing

```bash
mix test apps/llm_server/test
```

No test downloads a model: the router dispatches through
`LlmServer.Config.serving_module/0`, and `config/test.exs` points it at
`LlmServer.FakeServing`, which answers from a per-process script. The app is
also switched off in tests, so nothing binds port 8000.

Coverage:

* `chat_template_test.exs` — golden prompts for plain turns, tool definitions,
  assistant tool-call turns, grouped tool results, and thinking on/off
* `tool_calls_test.exs` — well-formed, malformed and multiple blocks, plus
  JSON argument edge cases
* `router_test.exs` — non-streaming and streaming requests, SSE framing,
  usage counts, context overflow, image rejection, health, models, tokenize
* `serving_test.exs` — stop-sequence handling and the not-started status
* `config_test.exs` — Hugging Face vs local model sources
