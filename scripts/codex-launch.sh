#!/usr/bin/env bash
set -euo pipefail

venv="${OMLX_VENV:-$HOME/.local/share/omlx-venv}"
omlx="${OMLX_BIN:-$venv/bin/omlx}"
if [[ ! -x "$omlx" && -z "${OMLX_BIN:-}" ]]; then
    if [[ -x "$HOME/.omlx/bin/omlx" ]]; then
        omlx="$HOME/.omlx/bin/omlx"
    else
        omlx=omlx
    fi
fi

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
    echo "Usage: scripts/codex-launch.sh [--model] MODEL [-- CODEX_ARGS...]"
    exit 0
fi
if [[ "${1:-}" == --model ]]; then shift; fi
model="${1:-}"
if [[ -z "$model" || "$model" == -* ]]; then
    echo "Supply an oMLX model slug. See --help." >&2
    exit 2
fi
shift
if [[ "${1:-}" == -- ]]; then shift; fi
exec "$omlx" launch codex --model "$model" --host "${OMLX_HOST:-127.0.0.1}" \
    --port "${OMLX_PORT:-8000}" -- "$@"
