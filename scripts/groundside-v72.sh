#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 2 || ( $# -gt 0 && $1 != --live ) || ( $# -eq 2 && ! $2 =~ ^groundside_[0-9]{3}(_control)?$ ) ]]; then
  echo "Usage: bash scripts/groundside-v72.sh [--live [question_id]]" >&2
  exit 2
fi
if [[ $# -eq 0 ]]; then
  exec mix agent.benchmark --suite spacenova
fi
: "${VENICE_API_KEY:?Export VENICE_API_KEY in this terminal before the live benchmark}"
export EDITOR_LLM_PROVIDER=venice VENICE_MODEL=qwen-4-35b-a3b
export VENICE_SYMBRELLA=1 VENICE_EVIDENCE=1 VENICE_INVESTIGATION=1
export VENICE_V6=1 VENICE_V7=1 VENICE_RECOVER_LENGTH=1
export VENICE_MAX_OUTPUT=8192 VENICE_FINAL_MAX_OUTPUT=16384
if [[ $# -eq 2 ]]; then
  exec mix agent.benchmark --live --question "$2" --limit-cents 2
fi
exec mix agent.benchmark --live --all --limit-cents 10
