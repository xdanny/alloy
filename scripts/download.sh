#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
venv="${OMLX_VENV:-$HOME/.local/share/omlx-venv}"
python="${OMLX_PYTHON:-$venv/bin/python}"
if [[ ! -x "$python" && -z "${OMLX_PYTHON:-}" ]]; then python=python3; fi

exec "$python" - "$root" "$root/locks/manifest.json" "${OMLX_MODEL_DIR:-}" "${OMLX_DRAFT_DIR:-}" "$@" <<'PY'
import json
from pathlib import Path
import sys
from huggingface_hub import snapshot_download

repo_root, manifest_path, models_arg, drafts_arg, *requested = sys.argv[1:]
sys.path.insert(0, repo_root)
from alloy import omlx

models_dir = Path(models_arg).expanduser() if models_arg else omlx.resolve_model_dirs()[0]
drafts_dir = Path(drafts_arg).expanduser() if drafts_arg else omlx.resolve_drafts_dir()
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
    (target / ".alloy-snapshot.json").write_text(
        json.dumps({"repo": entry["repo"], "revision": entry["revision"]}, indent=2) + "\n"
    )

needed_drafts = set()
for slug in selected:
    entry = models[slug]
    fetch(entry, models_dir / slug)
    if draft := entry.get("dflash"):
        needed_drafts.add(draft)

for draft_slug in sorted(needed_drafts):
    if draft_slug in drafts:
        fetch(drafts[draft_slug], drafts_dir / draft_slug)
PY
