#!/usr/bin/env python3
"""Apply 64 GB or 36 GB oMLX model profiles (with DFlash2 + MTP fallback)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
from typing import Any
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))


def read_json(path: Path, default: dict | None = None) -> dict:
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        if default is None:
            raise
        return default


def save_json(path: Path, value: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as handle:
        temp = Path(handle.name)
        try:
            json.dump(value, handle, indent=2)
            handle.write("\n")
            handle.flush()
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


def resolve_speculative(slug: str, settings: dict, drafts_dir: Path, mtp_available: set[str]) -> dict:
    """Resolve local DFlash2 draft path, falling back to MTP depth 2 if draft is absent."""
    resolved = dict(settings)
    if resolved.get("dflash_enabled") and resolved.get("dflash_draft_model"):
        draft = Path(str(resolved["dflash_draft_model"]))
        candidate = draft if draft.is_absolute() else drafts_dir / draft
        if (candidate / "config.json").is_file():
            resolved["dflash_draft_model"] = str(candidate)
            resolved["mtp_enabled"] = False
            resolved["mtp_fixed_depth"] = None
        else:
            resolved["dflash_enabled"] = False
            resolved["dflash_draft_model"] = None
            if slug in mtp_available:
                resolved["mtp_enabled"] = True
                resolved["mtp_fixed_depth"] = 2
    return resolved


def apply_offline(base: Path, models: dict, server: dict | None, *, host: str = "127.0.0.1") -> None:
    from alloy.cli import _ensure_loopback_admin_auth

    model_path = base / "model_settings.json"
    model_settings = read_json(model_path, {"version": 3, "models": {}})
    entries = model_settings.setdefault("models", {})
    for model, settings in models.items():
        current = entries.setdefault(model, {})
        for key, value in settings.items():
            if value is None:
                current.pop(key, None)
            else:
                current[key] = value
    save_json(model_path, model_settings)

    global_path = base / "settings.json"
    global_settings = read_json(global_path, {"version": "1.0"})
    global_settings.setdefault("model", {})["model_fallback"] = False
    if server:
        for section, values in server["settings"].items():
            if isinstance(values, dict):
                global_settings.setdefault(section, {}).update(values)
            else:
                global_settings[section] = values
    save_json(global_path, global_settings)
    _ensure_loopback_admin_auth(str(base), host, dict(os.environ))


def apply_online(client: Any, models: dict, import_models: set[str], *, explicit: bool) -> None:
    discovered = {entry["id"]: entry for entry in client.json("/admin/api/models")["models"]}
    missing = models.keys() - discovered.keys()
    if explicit and missing:
        raise ValueError(f"Models absent from oMLX: {', '.join(sorted(missing))}")
    available = {name: settings for name, settings in models.items() if name in discovered}
    if not available:
        raise ValueError("oMLX has discovered none of the pinned models")
    client.json("/admin/api/global-settings", {"model_fallback": False})

    for model, settings in available.items():
        if model in import_models:
            if discovered[model].get("loaded"):
                client.json(client.admin_model(model, "unload"), method="POST")
            result = client.json(client.admin_model(model, "import-mtplx"), method="POST")
            print(f"{model}: MTPLX {result.get('merge_mode', 'imported')}", file=sys.stderr)
        client.json(client.admin_model(model, "settings"), settings, method="PUT")
        mode = "dflash2" if settings.get("dflash_enabled") else ("mtp" if settings.get("mtp_enabled") else "base")
        print(f"{model}: settings applied ({mode}, ctx={settings.get('max_context_window')})", file=sys.stderr)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default=f"http://127.0.0.1:{os.getenv('OMLX_PORT', '8000')}")
    parser.add_argument("--base-path", type=Path, default=Path(os.getenv("OMLX_BASE_PATH", "~/.omlx")))
    parser.add_argument("--model-profile", choices=("64gb", "36gb"), default="64gb")
    parser.add_argument("--offline", action="store_true", help="write settings while the server is stopped")
    parser.add_argument("--server-profile", help="also configure this serving profile (offline only)")
    parser.add_argument("--model", action="append", help="model slug (repeatable, all by default)")
    args = parser.parse_args()
    if args.server_profile and not args.offline:
        parser.error("--server-profile requires --offline")

    manifest = read_json(ROOT / "locks" / "manifest.json")
    mtp_available = {m["slug"] for m in manifest["models"] if m["mtp"].get("available")}
    imports = {m["slug"] for m in manifest["models"] if "import_mtplx" in m["mtp"]}
    drafts_dir = Path(os.getenv("OMLX_DRAFT_DIR", str(args.base_path / "drafts"))).expanduser()

    spec = read_json(ROOT / "profiles" / f"models-{args.model_profile}.json")
    models = {
        model: resolve_speculative(model, spec["defaults"] | fields, drafts_dir, mtp_available)
        for model, fields in spec["models"].items()
        if not args.model or model in args.model
    }
    if unknown := set(args.model or ()) - models.keys():
        parser.error(f"unknown model(s) for {args.model_profile} profile: {', '.join(sorted(unknown))}")
    servers = read_json(ROOT / "profiles" / "servers.json")
    if args.server_profile and args.server_profile not in servers:
        parser.error(f"choose a server profile from {', '.join(servers)}")

    try:
        if args.offline:
            profile = servers.get(args.server_profile)
            apply_offline(args.base_path.expanduser(), models, profile, host=urlparse(args.base_url).hostname or "")
            if profile:
                print("\n".join(profile["args"]))
        else:
            from bench.serving.api import APIError, Client

            try:
                apply_online(Client(args.base_url, base_path=str(args.base_path)), models, imports, explicit=bool(args.model))
            except APIError as exc:
                parser.exit(1, f"{exc}\n")
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
