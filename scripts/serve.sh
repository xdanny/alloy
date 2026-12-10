#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
venv="${OMLX_VENV:-$HOME/.local/share/omlx-venv}"
base_path="${OMLX_BASE_PATH:-$HOME/.omlx}"
python="${OMLX_PYTHON:-$venv/bin/python}"
if [[ ! -x "$python" && -z "${OMLX_PYTHON:-}" ]]; then python=python3; fi
omlx="${OMLX_BIN:-$venv/bin/omlx}"
if [[ ! -x "$omlx" && -z "${OMLX_BIN:-}" ]]; then omlx=omlx; fi

profile=codex-64gb
case "${1:-}" in
    -h|--help)
        echo "Usage: scripts/serve.sh [codex-64gb|codex-36gb|bench-nocache|bench-ssd-only]"
        exit 0 ;;
    "") ;;
    *) profile="$1"; shift ;;
esac
if (( $# > 0 )); then echo "Unexpected serve arguments: $*" >&2; exit 2; fi
if ! command -v "$omlx" >/dev/null 2>&1; then
    echo "oMLX binary not found at '$omlx'. Run 'alloy setup --no-download' (or ./scripts/install.sh) first." >&2
    exit 127
fi

model_profile="${OMLX_MODEL_PROFILE:-$([[ "$profile" == codex-36gb ]] && echo 36gb || echo 64gb)}"
profile_args="$("$python" "$root/scripts/configure-models.py" --offline \
    --base-path "$base_path" --model-profile "$model_profile" --server-profile "$profile")"
args=()
while IFS= read -r arg; do [[ -n "$arg" ]] && args+=("$arg"); done <<< "$profile_args"

export OMLX_CACHE_ENABLED="$([[ "$profile" == bench-nocache ]] && echo false || echo true)"
export OMLX_HOT_CACHE_ONLY=false
export OMLX_HOT_CACHE_WRITE_THROUGH="$([[ "$profile" == bench-* ]] && echo false || echo true)"
export OMLX_MARKITDOWN_ENABLED=false
export OMLX_DECODE_BURST_MAX_STEPS="${OMLX_DECODE_BURST_MAX_STEPS:-64}"
export OMLX_DECODE_BURST_BUDGET_SINGLE_S="${OMLX_DECODE_BURST_BUDGET_SINGLE_S:-0.2}"

mem_args=(--memory-guard balanced)
if [[ -n "${OMLX_MEMORY_GUARD_GB:-}" ]]; then
    mem_args=(--memory-guard-gb "$OMLX_MEMORY_GUARD_GB")
elif [[ "$profile" == codex-36gb ]]; then
    mem_args=(--memory-guard-gb 27)
elif [[ "$profile" == codex-64gb ]]; then
    mem_args=(--memory-guard-gb 48)
elif [[ -n "${OMLX_MEMORY_GUARD:-}" ]]; then
    mem_args=(--memory-guard "$OMLX_MEMORY_GUARD")
fi

PYTHONPATH="$root${PYTHONPATH:+:$PYTHONPATH}" "$python" -c '
import json, os, pathlib, sys
from alloy import harnesses, omlx

base = pathlib.Path(sys.argv[1]).expanduser()
omlx.ensure_loopback_auth(base, "127.0.0.1", dict(os.environ))
manifest = json.loads((pathlib.Path(sys.argv[2]) / "locks" / "manifest.json").read_text(encoding="utf-8"))
port = os.environ.get("OMLX_PORT") or "8000"
harnesses.reconcile_loopback_auth(manifest, f"http://127.0.0.1:{port}")
' "$base_path" "$root" || true

exec "$omlx" serve --base-path "$base_path" --host 127.0.0.1 \
    --port "${OMLX_PORT:-8000}" --model-dir "${OMLX_MODEL_DIR:-$HOME/.omlx/models}" \
    --paged-ssd-cache-dir "${OMLX_CACHE_DIR:-$HOME/.omlx/cache}" --no-hf-cache \
    "${mem_args[@]}" --max-concurrent-requests 4 --sse-keepalive-mode chunk "${args[@]}"
