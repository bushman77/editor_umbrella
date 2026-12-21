# Llm

`apps/llm` is the local LLM boundary for `editor_umbrella`.

It owns three jobs:

1. starting and checking the local `llama-server` runtime,
2. building grounded editor context from the current workspace,
3. running editor questions through a native tool-calling loop against the local model.

The app is intentionally local-first. It is designed for code review, explanation, implementation guidance, and small refactor suggestions inside the browser editor without depending on a hosted API.

## Main Modules

| Module | Role |
| --- | --- |
| `Llm` | Public API for chat, tool chat, context building, and status checks. |
| `Llm.LlamaServer` | Starts and monitors a local `llama-server` process on `127.0.0.1:8000`. |
| `Llm.AxonServer` | Health and status of the sibling `llm_server` app, when the backend is `:axon`. |
| `Llm.Client` | Sends OpenAI-compatible chat requests to `llama-server`. |
| `Llm.ToolLoop` | Bounded tool-call loop: send messages + tools, run requested tools, repeat until a final answer. |
| `Llm.ToolRouter` | Tool definitions and execution, clamped to the trusted workspace root. |
| `Llm.ModelOutput` | Strips leaked `<think>` blocks and parses tool calls the server left as text. |
| `Llm.Budget` | Prompt and tool-result size limits derived from the profile's context size. |
| `Llm.Sampling` | Default sampling settings from the profile `sampling:` list. |
| `Llm.Profiles` | Lists the model profiles from config and switches between them at runtime. |
| `Llm.Settings` | User settings (profile, temperature, tool rounds) saved as JSON and applied at boot. |
| `Llm.Rag` | Editor-aware retrieval boundary. Builds project memory and returns a prompt-ready context pack. |
| `Llm.ProjectMemory` | In-memory project snapshot made of file summaries, file chunks, pinned refs, and recent refs. |
| `Llm.ContextPack` | Compact bundle of messages, refs, summaries, metadata, and token estimates for a single request. |
| `Llm.ContextPack.Builder` | Main prompt assembly path for grounded editor requests. |
| `Llm.Prompts` | Shared prompt helpers, message constructors, truncation, prompt stats, and legacy direct prompt builders. |
| `Llm.Conversation` | Stores recent turns and summaries for editor conversation continuity. |

## Editor Request Flow

The browser editor path currently runs through `EditorWeb.EditorLlm`:

```text
EditorWeb.EditorLlm.tool_agent_chat/2
  -> Llm.tool_chat/2
  -> Llm.ToolLoop.run/2
       -> Llm.Client.chat_completion/2   (llama-server /v1/chat/completions)
       -> Llm.ToolRouter.call/2          (when the model requests a tool)
```

The request includes:

- a stable system message (architectural lens, code rules, workspace root, tool rules),
- the selected file path, git status and related-file relationships,
- open editor buffers from `Editor.OpenFileCache`, capped by `Llm.Budget`,
- retrieved function bodies from other files (`Llm.Rag.snippet_context/4`), ranked by
  module/file mentions and question terms (`Llm.ContextPack.TermRetrieval`), using the
  cached project memory; docs and tests are only searched when the question asks,
- an intent contract for review/refactor/implementation questions,
- the editor tool schemas from `Llm.ToolRouter.tools/0`.

Everything that changes between requests goes in the user message so the system
message and tool schemas stay identical and llama-server can reuse its prompt cache.
Tool calls are scoped to the editor's open workspace (`workspace_root:`).

Open editor buffers are important because they may include unsaved edits. When buffer content overlaps with on-disk project-memory snippets, the assistant should prefer the buffer content.

## Prompting Layers

Prompting is split into several layers.

### 1. Project memory

`Llm.ProjectMemory.Builder` scans supported source files under the workspace root and builds:

- file summaries,
- module names,
- public symbols,
- file chunks,
- SHA hashes,
- basic metadata such as byte size and line count.

Elixir files are chunked by function when possible. Other files fall back to line-based chunks.

Supported extensions currently come from `Llm.Prompts.wanted_file?/1`:

```text
.ex .exs .heex .js .ts .tsx .json .md
```

Skipped paths include `_build`, `deps`, `node_modules`, `.git`, `.elixir_ls`, and generated static asset paths.

### 2. Context pack

`Llm.ContextPack.Builder` chooses the small set of refs and snippets that should be sent for one request.

The context pack includes:

- current file refs,
- retrieved project-context refs,
- open-file refs,
- related-file metadata,
- conversation summary,
- recent messages,
- final system/user messages,
- estimated token count.

The default prompt budget is `16_384` estimated tokens unless the caller passes another `:token_budget`.

### 3. Grounding contract

The main context-pack prompt tells the model to answer from visible snippets and relevant-file summaries. It also tells the model to name the exact file paths, modules, functions, assigns, plugs, callbacks, or events it used.

The grounding rules are meant to prevent common local-agent failures:

- inventing modules or application names,
- treating prior assistant messages as source-code evidence,
- assuming Phoenix Presence metadata is the authenticated user,
- claiming a function exists without seeing it in the snippets,
- proposing patches at the wrong event boundary.

### 4. Intent-specific contracts

`Llm.ContextPack.Builder` adds extra contracts for certain request types.

Refactor requests are detected with terms such as:

```text
refactor, rewrite, clean up, improve, restructure
```

Refactor responses should avoid whole-module dumps. They should return only changed functions/docs or a focused unified diff.

Review requests are detected with terms such as:

```text
review, check, audit, look over
```

Review responses should inspect the selected current file first and should not ask which file to review.

Implementation requests are detected with terms such as:

```text
how can, how do, implement, add, include, wire, connect, notify, broadcast, when, on join
```

Implementation responses should distinguish existing code from proposed code, avoid invented APIs, avoid unreachable callback changes, and name the visible producer/consumer boundary when event wiring is involved.

## Direct Chat Path

The lower-level direct chat path is still available:

```elixir
Llm.chat("Explain this module")
```

or:

```elixir
messages = [
  Llm.Prompts.system_message("You are a coding assistant."),
  Llm.Prompts.user_message("Explain this module.")
]

Llm.chat(messages)
```

Direct chat uses `Llm.Client`, which posts to:

```text
http://127.0.0.1:8000/v1/chat/completions
```

## Runtime Configuration

The local model config lives in the umbrella `config/llama.exs`, imported by
`config/config.exs`. It defines model profiles and picks one with `LLM_PROFILE`:

```bash
LLM_PROFILE=qwen3.6-35b mix phx.server   # default profile: qwen3-4b
```

Each profile sets the GGUF path, `context_size`, `max_tokens`, `micro_batch_size`,
a `sampling:` list, and `extra_args` appended verbatim to the `llama-server` command.

`Llm.LlamaServer` reads its llama.cpp path, bind address, chat-template flags,
sampling defaults, and startup timing from `config :llm`. Paths that can contain
`~` are expanded before use.

### Inference backends

Three backends can answer the editor's requests. `Llm.backend/0` picks one and
`Llm.Application` supervises only what that backend needs.

| Backend | Who answers | Selected with |
| --- | --- | --- |
| `:axon` (default on this branch) | the sibling `apps/llm_server` app: Bumblebee (Axon) on EXLA | `config/llm_server.exs`; nothing to set |
| `:http` | an external `llama-server` process this app starts and monitors | `LLM_BACKEND=llamacpp` |
| `:cpp` | the model loaded in-process through LlamaCppEx NIFs (`Llm.CppModel`) | `config :llm, backend: :cpp` |

```bash
mix phx.server                        # Axon -- the default on this branch
LLM_BACKEND=llamacpp mix phx.server   # back to llama-server, to compare
```

The default lives in `config/llm_server.exs`, not in the environment;
`LLM_BACKEND` only overrides it, as `LLM_PROFILE` overrides the default
profile. Flip `default_backend` there if main should keep llama.cpp as its
default.

Under `:axon`:

- `Llm.Application` starts neither `Llm.LlamaServer` nor `Llm.CppModel`;
- `apps/llm_server` binds `127.0.0.1:8000` and speaks the same
  OpenAI-compatible protocol, so `Llm.client/0` is still `Llm.Client` and the
  whole request path above is unchanged;
- `Llm.status/0` and `Llm.ready?/0` read that app's `/health` over HTTP
  through `Llm.AxonServer`. That keeps `apps/llm` free of any Nx dependency,
  and the status map keeps the shape `EditorWeb.SettingsMenu` already renders;
- `config/llm_server.exs` sets `:llm`'s `context_size` and `max_tokens` to the
  values the serving compiled, so `Llm.Budget` sizes prompts to what the
  server will actually accept.

What the `:axon` backend cannot do that llama.cpp can: reuse a prompt cache
between requests, grow its context window at runtime, honour per-request
sampling, serve images, or load a GGUF (including Ternary Bonsai). The
**Settings → Profile** menu keeps working but has no effect on which model is
served: profiles describe GGUF files and llama.cpp flags, and the Axon backend
reads its model from `config :llm_server, :model` instead. Saving a profile
asks for a restart that has nothing to restart
(`Llm.restart_server/0` returns `{:error, :no_server_to_restart}`); the
temperature setting is likewise ignored, while max tool rounds still applies
because the loop is editor-side. See `apps/llm_server/README.md` for the full
list, the VRAM figures and the EXLA install notes.

The default config assumes a local `llama.cpp` checkout at `~/llama.cpp` with the
server executable at `~/llama.cpp/build/bin/llama-server`.

### Ternary Bonsai 2.5 27B on Linux

The `bonsai-2.5-27b` profile uses the [PrismML CUDA build](https://github.com/PrismML-Eng/llama.cpp/releases/tag/prism-b12368-cefef7c)
and the [PTQ1_0 weights](https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF/blob/main/Ternary-Bonsai-2.5-27B-PTQ1_0.gguf).
It expects these files in your home directory.

- `~/opt/bonsai/bin/llama-server` with the bundled shared libraries alongside it
- `~/models/Ternary-Bonsai-2.5-27B-PTQ1_0.gguf`

Stop any standalone model server on port 8090 first to free GPU memory.
The editor manages its own server on `127.0.0.1:8000`. Select **Settings → Profile →
bonsai-2.5-27b** and save, or run this from the umbrella root for one session.

```bash
LLM_PROFILE=bonsai-2.5-27b mix phx.server
```

The profile uses 48 GPU layers, 8 CPU threads, flash attention and one slot.
The 16,384-token window reserves up to 3,072 tokens for the answer. The
server uses a Q8_0 KV cache. If the laptop runs out of memory or the cache
format is unsupported, select `bonsai-2.5-27b-8k` for the original cache,
8,192-token window and 2,048-token output limit.

The default Bonsai profile allows 10,312 characters per serialized tool
result. The editor measures the whole request before sending it and can
still shorten earlier results to make space.

- `editor_read_file` accepts inclusive `start_line` and `end_line`. Use
  `next_line` as the following `start_line` to continue a partial read.
- `editor_list_files` defaults to 500 entries. Continue with `start_entry`
  set to the returned `next_entry`, keeping the same filters.
- Text searches scan up to 5,000 files and default to 200 matching lines.
  If results are partial, narrow the path or search for a specific symbol.
  The message budget can reduce the number of lines or entries returned.

### Screenshots and images

For optional vision support, download the matching Q8_0 projector alongside
the Bonsai model. Restart the editor's model server after downloading it.

```bash
mkdir -p ~/models
curl -fL -C - --retry 5 --progress-bar \
  -o ~/models/Ternary-Bonsai-2.5-27B-mmproj-Q8_0.gguf \
  https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF/resolve/main/Ternary-Bonsai-2.5-27B-mmproj-Q8_0.gguf
```

In **Ask LLM**, paste a screenshot into the question field, drop it onto the
form, or choose **Attach**. Check the preview and use the × button to remove it.
Send one PNG or JPEG up to 8 MB with your question. With an empty question,
the editor asks Bonsai to describe the image.

The editor sends the image with the current question and available code context
to the local server. Chat history keeps the question and response. Attach the
image again if you need the model to see it on a later turn.

The managed server keeps the projector in system RAM and limits each image to
1,024 tokens. Crop small text or errors for better legibility. Without the
projector, Bonsai still starts in text mode. Qwen profiles remain text-only.

### Settings menu

The ☰ **Settings** button at the bottom of the editor sidebar (`EditorWeb.SettingsMenu`)
changes these at runtime, without editing config:

- **Profile**: any profile from `config/llama.exs`. Saving a different one restarts
  llama-server with that model (`Llm.restart_server/0`).
- **Temperature**: overrides the profile's sampling temperature; blank = profile default.
- **Max tool rounds**: tool-call rounds per question (1 to 24, default 12).
  Saved values still apply. Start with `LLM_MAX_TOOL_ROUNDS=12` to override
  an older saved limit for one session without editing the settings file.
- **Theme**: System / Light / Dark.

`Llm.Settings` saves them to `~/.config/editor_umbrella/llm_settings.json` and applies
them at boot. `LLM_PROFILE`, when set, still overrides the saved profile at boot.

The menu also shows llama-server status. A missing executable or model file is reported
there (`Llm.LlamaServer` records it instead of crashing), and the app keeps running.

## Prompt Debugging

Useful inspection points from IEx:

```elixir
Llm.status()
Llm.ready?()
Llm.LlamaServer.model_path()
Llm.LlamaServer.server_args()
```

Build a context pack manually:

```elixir
{:ok, context} =
  Llm.build_context(
    File.cwd!(),
    "apps/editor_web/lib/editor_web/live/editor_live.ex",
    "Review this file",
    token_budget: 16_384
  )

context.pack.estimated_tokens
Llm.ContextPack.referenced_paths(context.pack)
Enum.map(context.messages, &{&1.role, String.slice(&1.content, 0, 120)})
```

See prompt statistics:

```elixir
Llm.Prompts.stats(context.messages)
```

## Testing

Run the LLM app tests from the umbrella root:

```bash
mix test apps/llm/test
```

Useful focused tests are in:

```text
apps/llm/test/llm_test.exs
```

The current tests cover:

- disabled LLM behavior,
- model path config,
- folder/file prompt construction,
- truncation behavior,
- related-file specs,
- open-file context,
- RAG context construction,
- conversation memory,
- token-budget trimming,
- function-based Elixir chunking,
- grounding instructions,
- review/refactor/implementation contracts.

## Development Notes

When changing prompting behavior, update the tests with the prompt contract you expect.

Good places to change behavior:

- `Llm.ContextPack.Builder` for RAG context selection and direct context-pack messages.
- `EditorWeb.EditorLlm.tool_agent_chat/2` for the editor modal's system/user messages.
- `Llm.ToolLoop` and `Llm.ModelOutput` for how model replies and tool calls are handled.
- `Llm.Prompts` for shared helpers, message constructors, truncation, and legacy direct prompt builders.
- `EditorWeb.EditorLlm` for what editor state is passed into the LLM request.

Avoid adding new prompt rules to only one path unless that path is intentionally the only caller.
