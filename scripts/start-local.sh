#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LLM_SYMBRELLA="${LLM_SYMBRELLA:-1}"
export LLM_EMBEDDINGS="${LLM_EMBEDDINGS:-1}"
exec python3 -I scripts/editor_launcher.py
