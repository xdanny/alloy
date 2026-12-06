#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source_dir="${OMLX_SOURCE_DIR:-$HOME/.local/src/omlx}"
venv="${OMLX_VENV:-$HOME/.local/share/omlx-venv}"
read_lock() {
    python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["runtime"][sys.argv[2]])' \
        "$root/locks/manifest.json" "$1"
}

if [[ "$(uname -s):$(uname -m)" != Darwin:arm64 ]]; then
    echo "oMLX requires macOS on Apple silicon." >&2
    exit 1
fi

revision="$(read_lock revision)"
repo="$(read_lock repo)"
python_version="$(read_lock python)"
mlx_version="$(read_lock mlx)"
if [[ ! -d "$source_dir/.git" ]]; then
    mkdir -p "$(dirname -- "$source_dir")"
    git clone --no-checkout "https://github.com/$repo.git" "$source_dir"
fi
if ! git -C "$source_dir" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$source_dir" fetch "https://github.com/$repo.git" "$revision"
fi
if [[ "$(git -C "$source_dir" rev-parse --verify HEAD 2>/dev/null || true)" != "$revision" ]]; then
    git -C "$source_dir" checkout --detach "$revision"
fi
if [[ -n "$(git -C "$source_dir" status --porcelain --untracked-files=no)" ]]; then
    echo "Tracked changes in the oMLX checkout prevent a pinned build: $source_dir" >&2
    exit 1
fi

if [[ ! -x "$venv/bin/python" ]]; then
    if command -v "python$python_version" >/dev/null; then
        "python$python_version" -m venv "$venv"
    elif command -v uv >/dev/null; then
        uv venv --seed --python "$python_version" "$venv"
    else
        echo "Install Python $python_version or uv to create $venv." >&2
        exit 1
    fi
fi
"$venv/bin/python" -c 'import sys; assert ".".join(map(str, sys.version_info[:2])) == sys.argv[1]' "$python_version"
xcrun --find metal >/dev/null
OMLX_WITH_CUSTOM_KERNEL=1 "$venv/bin/python" -m pip install "$source_dir" xgrammar tiktoken
"$venv/bin/python" - "$revision" "$mlx_version" "$venv" <<'PY'
import json
from pathlib import Path
import sys

import mlx.core as mlx
from omlx.custom_kernels import native_kernel_status

revision, required_mlx, venv = sys.argv[1:]
status = native_kernel_status()
if mlx.__version__ != required_mlx or not status or not all(item["available"] for item in status.values()):
    raise SystemExit(f"Native Metal verification failed (MLX {mlx.__version__}): {status}")
path = Path(venv) / ".omlx-build.json"
path.write_text(json.dumps({"revision": revision, "mlx": mlx.__version__, "native_kernels": status}) + "\n")
print(f"Verified oMLX {revision}, MLX {mlx.__version__}, and {len(status)} native Metal kernel packages")
PY
