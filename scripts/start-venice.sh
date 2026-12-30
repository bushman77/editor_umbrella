#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export EDITOR_LLM_PROVIDER=venice
export VENICE_MODEL="${VENICE_MODEL:-qwen-4-35b-a3b}"
export LLM_SYMBRELLA="${LLM_SYMBRELLA:-1}"
export LLM_EMBEDDINGS="${LLM_EMBEDDINGS:-1}"
export VENICE_SYMBRELLA=1
export VENICE_EVIDENCE=1
export VENICE_INVESTIGATION=1
export VENICE_MAX_OUTPUT=8192
export VENICE_FINAL_MAX_OUTPUT=16384
export VENICE_RECOVER_LENGTH=1
export VENICE_V6=1
export VENICE_V7=1
exec python3 -I scripts/editor_launcher.py
