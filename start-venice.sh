#!/usr/bin/env bash
set -euo pipefail

cd "$HOME/editor_umbrella"
export EDITOR_LLM_PROVIDER=venice
export VENICE_MODEL=qwen-4-35b-a3b
export VENICE_SYMBRELLA=1
export VENICE_EVIDENCE=1
export VENICE_INVESTIGATION=1
export VENICE_MAX_OUTPUT=8192
export VENICE_FINAL_MAX_OUTPUT=16384
export VENICE_RECOVER_LENGTH=1
export VENICE_V6=1
export VENICE_V7=1

exec mix phx.server
