"""Hardware-aware oMLX model and server profile application (offline and online)."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
import json
import os
from pathlib import Path
import sys
import tempfile
from typing import Any
from urllib.parse import urlparse

from alloy import omlx


def _read_json(path: Path, default: dict[str, Any] | None = None) -> dict[str, Any]:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        if default is None:
            raise
        return default


def _save_json(path: Path, value: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False, encoding="utf-8") as handle:
        temp = Path(handle.name)
        try:
            json.dump(value, handle, indent=2)
            handle.write("\n")
            handle.flush()
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


def resolve_speculative(
    slug: str, settings: Mapping[str, Any], drafts_dir: Path, mtp_available: set[str],
) -> dict[str, Any]:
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


def resolve_model_profiles(
    manifest: Mapping[str, Any],
    *,
    model_profile: str = "64gb",
    models: Sequence[str] | None = None,
    drafts_dir: Path,
) -> dict[str, dict[str, Any]]:
    """Build per-model oMLX settings from profiles/models-{64gb,36gb}.json."""
    mtp_available = {m["slug"] for m in manifest.get("models", []) if m.get("mtp", {}).get("available")}
    spec = _read_json(omlx.ROOT / "profiles" / f"models-{model_profile}.json")
    selected = set(models) if models else None
    if selected and (unknown := selected - spec["models"].keys()):
        raise ValueError(f"Unknown model(s) for {model_profile} profile: {', '.join(sorted(unknown))}")
    return {
        slug: resolve_speculative(slug, spec["defaults"] | fields, drafts_dir, mtp_available)
        for slug, fields in spec["models"].items()
        if selected is None or slug in selected
    }


def load_server_profile(name: str) -> dict[str, Any]:
    servers = _read_json(omlx.ROOT / "profiles" / "servers.json")
    if name not in servers:
        raise ValueError(f"Unknown server profile {name!r}; choose from {', '.join(servers)}")
    return servers[name]


def write_offline_profile(
    base_path: Path,
    models: Mapping[str, Mapping[str, Any]],
    server: Mapping[str, Any] | None = None,
    *,
    host: str = "127.0.0.1",
    env: Mapping[str, str] | None = None,
) -> None:
    """Persist model_settings.json and settings.json while oMLX is stopped."""
    base = base_path.expanduser()
    model_path = base / "model_settings.json"
    model_settings = _read_json(model_path, {"version": 3, "models": {}})
    entries = model_settings.setdefault("models", {})
    for model, settings in models.items():
        current = entries.setdefault(model, {})
        for key, value in settings.items():
            if value is None:
                current.pop(key, None)
            else:
                current[key] = value
    _save_json(model_path, model_settings)

    global_path = base / "settings.json"
    global_settings = _read_json(global_path, {"version": "1.0"})
    global_settings.setdefault("model", {})["model_fallback"] = False
    if server:
        for section, values in server.get("settings", {}).items():
            if isinstance(values, dict):
                global_settings.setdefault(section, {}).update(values)
            else:
                global_settings[section] = values
    _save_json(global_path, global_settings)
    omlx.ensure_loopback_auth(base, host, dict(os.environ if env is None else env))


def apply_offline(
    manifest: Mapping[str, Any],
    *,
    base_path: Path | None = None,
    model_profile: str = "64gb",
    server_profile: str | None = None,
    models: Sequence[str] | None = None,
    host: str = "127.0.0.1",
    env: Mapping[str, str] | None = None,
) -> list[str]:
    """Apply a hardware/benchmark profile offline and return extra `omlx serve` CLI args."""
    resolved_base = base_path.expanduser() if base_path is not None else omlx.resolve_base_path(env)
    drafts_dir = omlx.resolve_drafts_dir(base_path=resolved_base, env=env)
    resolved_models = resolve_model_profiles(
        manifest, model_profile=model_profile, models=models, drafts_dir=drafts_dir,
    )
    server = load_server_profile(server_profile) if server_profile else None
    write_offline_profile(resolved_base, resolved_models, server, host=host, env=env)
    return list(server.get("args", [])) if server else []


def apply_online(
    manifest: Mapping[str, Any],
    *,
    base_url: str | None = None,
    base_path: Path | None = None,
    model_profile: str = "64gb",
    models: Sequence[str] | None = None,
    env: Mapping[str, str] | None = None,
) -> None:
    """Push hardware/benchmark model settings to a running oMLX server over HTTP."""
    from bench.serving.api import Client

    resolved_base = base_path.expanduser() if base_path is not None else omlx.resolve_base_path(env)
    resolved_url = base_url or omlx.resolve_base_url(base_path=resolved_base, env=env)
    drafts_dir = omlx.resolve_drafts_dir(base_path=resolved_base, env=env)
    resolved_models = resolve_model_profiles(
        manifest, model_profile=model_profile, models=models, drafts_dir=drafts_dir,
    )
    import_models = {m["slug"] for m in manifest.get("models", []) if "import_mtplx" in m.get("mtp", {})}
    explicit = bool(models)

    client = Client(resolved_url, base_path=str(resolved_base))
    discovered = {entry["id"]: entry for entry in client.json("/admin/api/models")["models"]}
    missing = resolved_models.keys() - discovered.keys()
    if explicit and missing:
        raise ValueError(f"Models absent from oMLX: {', '.join(sorted(missing))}")
    available = {name: settings for name, settings in resolved_models.items() if name in discovered}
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


def default_memory_guard_for_profile(profile: str, env: Mapping[str, str] | None = None) -> list[str]:
    """Return `--memory-guard*` CLI args for a benchmark server profile."""
    env = os.environ if env is None else env
    if (explicit := (env.get("OMLX_MEMORY_GUARD_GB") or "").strip()):
        return ["--memory-guard-gb", explicit]
    if profile == "codex-36gb":
        return ["--memory-guard-gb", "27"]
    if profile == "codex-64gb":
        return ["--memory-guard-gb", "48"]
    if (tier := (env.get("OMLX_MEMORY_GUARD") or "").strip()):
        return ["--memory-guard", tier]
    return ["--memory-guard", "balanced"]


def host_from_url(base_url: str) -> str:
    return urlparse(base_url).hostname or "127.0.0.1"


def recommend_for_ram(ram_gb: float | None) -> dict[str, Any]:
    """Recommend hardware profile and starter model slug from total Apple Silicon unified memory."""
    if ram_gb is None or ram_gb >= 48:
        return {
            "tier": "64gb+",
            "model_profile": "64gb",
            "server_profile": "codex-64gb",
            "model": "qwen4-35b-oq6e-mtp",
            "alias": "qwen4-6bit",
            "reason": "64+ GiB unified memory fits Qwen4 35B oQ6e (~29-30 GiB RAM with SSD PLE + DFlash2 Q4).",
        }
    if ram_gb >= 32:
        return {
            "tier": "36gb",
            "model_profile": "36gb",
            "server_profile": "codex-36gb",
            "model": "qwen4-35b-oq5e-mtp",
            "alias": "qwen4-5bit",
            "reason": "36 GiB unified memory fits Qwen4 35B oQ5e (~25-26 GiB RAM with SSD PLE + DFlash2 Q4).",
        }
    return {
        "tier": "24gb",
        "model_profile": "36gb",
        "server_profile": "codex-36gb",
        "model": "inkling-2-mini-oq4e-mtp",
        "alias": "inkling",
        "reason": "24-32 GiB unified memory fits Inkling-2-Mini oQ4e (~17-18 GiB RAM with DFlash2 Q4).",
    }
