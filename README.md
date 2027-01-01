# Editor.Umbrella

`editor_umbrella` is a Phoenix umbrella project for a browser-based text editor with local and Venice LLM providers.

The goal of the project is to combine a lightweight file editor, persistent workspace state, and an on-device code assistant into one development environment.

## Working with a mixed-language project

Open the project root and choose **Ask LLM**. Start in **Investigate** or **Plan** for read-only tools. The assistant can inventory languages with `editor_workspace_languages` and inspect source with `editor_source_outline`. Python outlines use the standard-library AST; Tree-sitter outlines are available for languages with parser packages installed. Outlines report scopes and line ranges to help locate code. The persistent semantic symbol and reference index is currently Elixir-only; other supported languages are available through project memory, structural chunks, source outlines, and text search. Treat outline entries as leads and read the source before relying on them.

For a local tool-capable model run `LLM_SYMBRELLA=1 mix phx.server` and select the local provider. This opts into Symbrella evidence for local investigations. The model must support tool calls and have room for their results. Venice authentication, remote usage charges and provider-specific output settings apply only to Venice. For remote use export `VENICE_API_KEY` privately in the server environment and run `LLM_SYMBRELLA=1 bash start-venice.sh` from the default checkout. Remote prompts can include code, diffs and command output.

### Review an implementation

1. Save open buffers. Choose **Implement** for one request. Specify the files in scope and the validation command.
2. Inspect each proposed diff before choosing **Apply this diff**. Declining closes the review. An approved edit can be undone in the session while the disk contents still match the edit. Keep a Git checkpoint for larger changes.
3. Check the working directory and each argument before choosing **Run once**. Only run trusted projects. Build scripts run as your user and can access files outside the workspace or use the network. Undo covers reviewed file edits only. It cannot reverse command side effects.
4. Check the exit status and output. Ask for a smaller task if the request reaches 12 actions or six file edits. Commands have a 120-second limit and show bounded output. Run long batches separately.

For example, ask the assistant to inspect a C# project, propose one change, then request `dotnet build tools/unreal/UnrealInterchange.csproj` from the root. The task tool takes a program and an argument array. It also accepts a relative .NET DLL, Python scripts, and selected test or build commands for Mix, Cargo, Node, npm, Go, CMake, Maven and Gradle. Shell pipelines are unavailable.

### Linux dependencies

Install ripgrep, diffutils, Python 3 and the relevant project SDKs. Complete small Python files use the standard AST parser. To enable structural C# outlines, create a trusted environment outside the inspected project before starting Phoenix.

```bash
python3 -m venv "$HOME/.local/share/editor-parser"
export LLM_PARSER_PYTHON="$HOME/.local/share/editor-parser/bin/python"
"$LLM_PARSER_PYTHON" -m pip install --only-binary=:all: 'tree-sitter>=0.25,<0.26' 'tree-sitter-c-sharp>=0.23,<0.24'
```

Additional grammar wheels such as `tree-sitter-rust`, `tree-sitter-cpp`, `tree-sitter-javascript` and `tree-sitter-typescript` can be installed in the same environment. Missing parsers and partial file reads fall back to lexical candidates. Outlines do not establish runtime behavior.

## What This Project Does

The app currently centers around a LiveView-powered editor interface that can:

- browse folders and drill into files
- open and edit files in the browser
- save files back to disk
- remember the last open folder and file across reloads
- ask a locally running LLM questions about the file you currently have open
- render LLM responses inside the editor UI
- preserve LLM modal state in local storage
- support richer editor behavior through JavaScript hooks

The LLM integration is designed to work with a local `llama-server` process, so questions about the current file can be answered without depending on a hosted API.

## Umbrella Apps

This umbrella currently includes:

- `apps/editor`
  Core application code and shared editor domain logic.

- `apps/editor_web`
  Phoenix web interface, LiveView UI, assets, hooks, and browser-side editor behavior.

- `apps/llm`
  Local LLM integration, prompt construction, client requests, and `llama-server` lifecycle management.

## Architecture

At a high level:

- `EditorWeb.EditorLive` drives the file browser and editing workflow.
- The editor UI keeps track of the current file, current content, dirty state, and save lifecycle.
- LLM prompt construction lives in `Llm.Prompts`.
- LLM requests go through `Llm` and `Llm.Client`.
- `Llm.LlamaServer` is responsible for starting and monitoring the local model server.
- JavaScript hooks in `apps/editor_web/assets/js/app.js` handle client-side state persistence and enhanced editor behavior.

## Local LLM Workflow

The project is set up to use a local model server instead of a hosted provider.

Current direction:

- start `llama-server` from the `llm` app when needed
- send the current in-memory file contents to the model
- ask questions about the active file directly from the editor UI
- keep prompts centralized so editor behaviors stay predictable

This makes the editor useful for:

- reviewing a file
- explaining code
- answering questions about unsaved changes
- experimenting with refactors before applying them manually

For **Ternary Bonsai 2.5 27B**, see the [PrismML setup and model selection guide](apps/llm/README.md#ternary-bonsai-25-27b-on-linux).

## Development

From the umbrella root:

```bash
mix setup
```

Start the Phoenix app:

```bash
mix phx.server
```

If you are working on frontend assets, build them with:

```bash
mix assets.build
```

Run the project checks:

```bash
mix precommit
```

## Direction

This project is not just a text area with chat attached to it.

The intended direction is a practical editor experience where LLM features are tied to concrete editing workflows, such as:

- ask about the current file
- explain a selected region
- review a file
- propose a refactor
- generate code or tests in context

The emphasis is on keeping the model useful, local, and grounded in the file being edited.
