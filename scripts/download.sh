#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
venv="${OMLX_VENV:-$HOME/.local/share/omlx-venv}"
python="${OMLX_PYTHON:-$venv/bin/python}"
if [[ ! -x "$python" && -z "${OMLX_PYTHON:-}" ]]; then python=python3; fi

exec "$python" - "$root/locks/manifest.json" "${OMLX_MODEL_DIR:-$HOME/.omlx/models}" "${OMLX_DRAFT_DIR:-$HOME/.omlx/drafts}" "$@" <<'PY'
import json
from pathlib import Path
import sys
from huggingface_hub import snapshot_download

manifest_path, models_dir, drafts_dir, *requested = sys.argv[1:]
manifest = json.loads(Path(manifest_path).read_text())
models = {m["slug"]: m for m in manifest["models"]}
drafts = {d["slug"]: d for d in manifest.get("drafts", [])}
selected = requested or list(models)
if unknown := [s for s in selected if s not in models]:
    raise SystemExit(f"Unknown model slug(s): {', '.join(unknown)}")

def fetch(entry: dict, target: Path) -> None:
    target.mkdir(parents=True, exist_ok=True)
    print(f"Downloading {entry['slug']} ({entry['repo']} @ {entry['revision'][:12]}) -> {target}", flush=True)
    snapshot_download(repo_id=entry["repo"], revision=entry["revision"], local_dir=str(target), max_workers=8)
    (target / ".codex-mlx-bench-snapshot.json").write_text(
        json.dumps({"repo": entry["repo"], "revision": entry["revision"]}, indent=2) + "\n"
    )

needed_drafts = set()
for slug in selected:
    entry = models[slug]
    fetch(entry, Path(models_dir).expanduser() / slug)
    if draft := entry.get("dflash"):
        needed_drafts.add(draft)

for draft_slug in sorted(needed_drafts):
    if draft_slug in drafts:
        fetch(drafts[draft_slug], Path(drafts_dir).expanduser() / draft_slug)
PY
