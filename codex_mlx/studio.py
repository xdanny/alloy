"""JSON bridge and persistent template worker for CodexMLX Studio (macOS SwiftUI app)."""

from __future__ import annotations

import argparse
from collections import OrderedDict
import importlib
import inspect
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any
from urllib.parse import urlparse

BRIDGE_VERSION = 1
ROOT = Path(__file__).resolve().parents[1]

ALIASES = {
    "qwen4-6bit": "qwen4-35b-oq6e-mtp",
    "qwen4-5bit": "qwen4-35b-oq5e-mtp",
    "qwen4": "qwen4-35b-oq4e-mtp",
    "qwen4-unsloth": "qwen4-35b-unsloth-4bit",
    "qwen3.5": "qwen3.5-35b-optiq-4bit",
    "inkling": "inkling-2-mini-oq4e-mtp",
}
SLUG_TO_ALIAS = {v: k for k, v in ALIASES.items()}

BINARY_CANDIDATES: dict[str, list[str]] = {
    "codex": ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "~/.local/bin/codex"],
    "pi": ["/opt/homebrew/bin/pi", "/usr/local/bin/pi", "~/.local/bin/pi"],
    "opencode": ["~/.opencode/bin/opencode", "/opt/homebrew/bin/opencode", "~/.local/bin/opencode"],
    "claude": ["~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude"],
    "t3": ["~/.local/bin/t3", "/opt/homebrew/bin/t3", "/usr/local/bin/t3"],
}

INSTALL_HINTS: dict[str, str] = {
    "codex": "npm install -g @openai/codex",
    "pi": "npm install -g @earendil-works/pi-coding-agent",
    "opencode": "curl -fsSL https://opencode.ai/install | bash",
    "claude": "npm install -g @anthropic-ai/claude-code",
    "t3": "Install T3 Code for macOS (https://t3.chat / T3 Code app) + `npm install -g @earendil-works/pi-coding-agent`, then run `uv run codex-mlx pi --configure-t3`",
}


def _read_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def _envelope_ok(data: Any) -> dict[str, Any]:
    return {"bridge": BRIDGE_VERSION, "ok": True, "data": data}


def _envelope_err(code: str, message: str, hint: str = "") -> dict[str, Any]:
    return {
        "bridge": BRIDGE_VERSION,
        "ok": False,
        "error": {"code": code, "message": message, "hint": hint},
    }


def _emit(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _venv(manifest: dict[str, Any]) -> Path:
    return Path(os.getenv("OMLX_VENV", manifest["runtime"]["venv"])).expanduser().resolve()


def _models_dir() -> Path:
    return Path(os.getenv("OMLX_MODEL_DIR", "~/.omlx/models")).expanduser()


def _drafts_dir() -> Path:
    return Path(os.getenv("OMLX_DRAFT_DIR", "~/.omlx/drafts")).expanduser()


def _normalize_urls(base_url: str) -> tuple[str, str, int]:
    clean = base_url.rstrip("/")
    if clean.endswith("/v1"):
        root_url = clean[:-3]
        openai_url = clean
    else:
        root_url = clean
        openai_url = f"{clean}/v1"
    parsed = urlparse(root_url)
    port = parsed.port or (443 if parsed.scheme == "https" else 8000)
    return root_url, openai_url, port


def _find_binary(name: str) -> str | None:
    for raw in BINARY_CANDIDATES.get(name, []):
        candidate = Path(raw).expanduser()
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    found = shutil.which(name)
    if found:
        return found
    try:
        res = subprocess.run(
            ["/bin/zsh", "-lic", f"command -v {shlex.quote(name)}"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        out = res.stdout.strip().splitlines()
        if res.returncode == 0 and out and Path(out[-1]).is_file():
            return out[-1]
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


def _binary_version(binary: str | None) -> str | None:
    if not binary:
        return None
    try:
        res = subprocess.run(
            [binary, "--version"],
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
        text = (res.stdout or res.stderr).strip()
        if text:
            return text.splitlines()[0].strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


def _detect_t3_app() -> str | None:
    apps = Path("/Applications")
    if apps.is_dir():
        for entry in sorted(apps.iterdir()):
            if entry.name.startswith("T3 Code") and entry.suffix == ".app":
                return str(entry)
    return None


def _atomic_write_with_backup(path: Path, content: str, *, dry_run: bool) -> dict[str, Any]:
    before = path.read_text(encoding="utf-8") if path.is_file() else None
    backup: str | None = None
    if before is not None and before != content:
        backup = f"{path}.{int(time.time())}.bak"
    if not dry_run and before != content:
        path.parent.mkdir(parents=True, exist_ok=True)
        if backup is not None:
            shutil.copy2(path, backup)
        fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(content)
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    return {
        "path": str(path),
        "before": before,
        "after": content,
        "backup": backup,
        "changed": before != content,
    }


def configure_pi(
    manifest: dict[str, Any],
    *,
    model: str,
    thinking: str = "high",
    base_url: str = "http://127.0.0.1:8000",
    configure_t3: bool = False,
    make_default: bool = False,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely upsert oMLX models into ~/.pi/agent/{models,settings}.json and optionally enable Pi in T3 Code."""
    agent_dir = Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    _, openai_url, _ = _normalize_urls(base_url)

    models_path = agent_dir / "models.json"
    existing_models = _read_json(models_path) if models_path.is_file() else {}
    updated_models = json.loads(json.dumps(existing_models))
    existing_omlx = updated_models.get("providers", {}).get("omlx", {})
    existing_list = [m for m in existing_omlx.get("models", []) if isinstance(m, dict) and "id" in m]
    by_id: dict[str, dict[str, Any]] = {m["id"]: dict(m) for m in existing_list}

    pi_thinking_map = {
        "off": "off",
        "minimal": None,
        "low": "low",
        "medium": "medium",
        "high": "high",
        "xhigh": "xhigh",
        "max": None,
    }
    pi_omlx_compat = {
        "supportsReasoningEffort": True,
        "thinkingFormat": "chat-template",
        "chatTemplateKwargs": {
            "enable_thinking": {"$var": "thinking.enabled"},
            "reasoning_effort": {"$var": "thinking.effort", "omitWhenOff": True},
            "preserve_thinking": True,
        },
    }

    for entry in manifest["models"]:
        slug = entry["slug"]
        ctx = entry.get("context_window", 262144)
        by_id[slug] = {
            "id": slug,
            "name": f"{slug} ({ctx // 1024}K)",
            "reasoning": True,
            "thinkingLevelMap": pi_thinking_map,
            "input": ["text", "image"],
            "contextWindow": ctx,
            "maxTokens": 65536,
            "compat": pi_omlx_compat,
            "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        }
    if model and model not in by_id:
        by_id[model] = {
            "id": model,
            "name": model,
            "reasoning": True,
            "thinkingLevelMap": pi_thinking_map,
            "input": ["text", "image"],
            "contextWindow": 262144,
            "maxTokens": 65536,
            "compat": pi_omlx_compat,
            "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
        }
    for m_obj in by_id.values():
        if m_obj.get("reasoning", True):
            m_obj.setdefault("thinkingLevelMap", pi_thinking_map)
            m_obj.setdefault("compat", pi_omlx_compat)

    omlx_provider = dict(existing_omlx)
    omlx_provider.update({
        "baseUrl": openai_url,
        "api": "openai-completions",
        "apiKey": omlx_provider.get("apiKey") or os.getenv("OMLX_API_KEY", "omlx-local"),
        "authHeader": True,
        "models": list(by_id.values()),
    })
    updated_models.setdefault("providers", {})["omlx"] = omlx_provider

    settings_path = agent_dir / "settings.json"
    existing_settings = _read_json(settings_path) if settings_path.is_file() else {}
    updated_settings = json.loads(json.dumps(existing_settings))
    if make_default or not existing_settings.get("defaultModel"):
        updated_settings.update({
            "defaultProvider": "omlx",
            "defaultModel": model,
            "defaultThinkingLevel": thinking,
        })
    elif existing_settings.get("defaultProvider") == "omlx":
        updated_settings["defaultThinkingLevel"] = thinking

    writes = [
        _atomic_write_with_backup(models_path, json.dumps(updated_models, indent=2) + "\n", dry_run=dry_run),
        _atomic_write_with_backup(settings_path, json.dumps(updated_settings, indent=2) + "\n", dry_run=dry_run),
    ]

    if configure_t3:
        t3_settings = Path(os.getenv("T3_SETTINGS_PATH", "~/.t3/userdata/settings.json")).expanduser()
        existing_t3 = _read_json(t3_settings) if t3_settings.is_file() else {}
        updated_t3 = json.loads(json.dumps(existing_t3))
        # Preserve existing fields (such as usageAccess) on providerInstances.pi!
        existing_pi_inst = dict(updated_t3.get("providerInstances", {}).get("pi", {}))
        existing_pi_inst["driver"] = "pi"
        existing_pi_inst["enabled"] = True
        updated_t3.setdefault("providerInstances", {})["pi"] = existing_pi_inst
        writes.append(
            _atomic_write_with_backup(t3_settings, json.dumps(updated_t3, indent=2) + "\n", dry_run=dry_run)
        )

    return {
        "client": "pi",
        "agent_dir": str(agent_dir),
        "model": model,
        "thinking": thinking,
        "configure_t3": configure_t3,
        "make_default": make_default,
        "dry_run": dry_run,
        "writes": writes,
    }


def configure_opencode(
    manifest: dict[str, Any],
    *,
    model: str,
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    make_default: bool = False,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely add/update provider.omlx in ~/.config/opencode/opencode.json without clobbering default model."""
    config_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
    _, openai_url, _ = _normalize_urls(base_url)

    existing = _read_json(config_path) if config_path.is_file() else {}
    updated = json.loads(json.dumps(existing))
    updated.setdefault("provider", {})

    models_map: dict[str, Any] = {}
    for entry in manifest["models"]:
        slug = entry["slug"]
        ctx = context_window if (slug == model and context_window) else entry.get("context_window", 262144)
        models_map[slug] = {
            "name": slug,
            "modalities": {"input": ["text", "image"], "output": ["text"]},
            "attachment": True,
            "limit": {"context": ctx, "output": 65536},
        }
    if model and model not in models_map:
        models_map[model] = {
            "name": model,
            "modalities": {"input": ["text"], "output": ["text"]},
            "limit": {"context": context_window or 262144, "output": 65536},
        }

    provider_block: dict[str, Any] = {
        "npm": "@ai-sdk/openai-compatible",
        "name": "oMLX",
        "options": {"baseURL": openai_url},
        "models": models_map,
    }
    api_key = os.getenv("OMLX_API_KEY")
    if api_key:
        provider_block["options"]["apiKey"] = api_key
    updated["provider"]["omlx"] = provider_block

    if make_default and model:
        updated["model"] = f"omlx/{model}"

    write_info = _atomic_write_with_backup(config_path, json.dumps(updated, indent=2) + "\n", dry_run=dry_run)
    return {
        "client": "opencode",
        "model": model,
        "make_default": make_default,
        "dry_run": dry_run,
        "writes": [write_info],
    }


def configure_codex_profile(
    manifest: dict[str, Any],
    *,
    model: str,
    thinking: str = "high",
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
) -> dict[str, Any]:
    """Write self-contained ~/.codex/omlx.config.toml + model catalog JSON without touching config.toml."""
    import hashlib

    _, openai_url, _ = _normalize_urls(base_url)
    codex_home = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
    profile_path = codex_home / "omlx.config.toml"
    endpoint_hash = hashlib.sha256(openai_url.encode("utf-8")).hexdigest()[:12]
    catalog_path = codex_home / f"omlx-codex-models-{endpoint_hash}.json"

    # Build Codex model catalog matching oMLX's format
    catalog_models = []
    for entry in manifest["models"]:
        slug = entry["slug"]
        ctx = context_window if (slug == model and context_window) else entry.get("context_window", 262144)
        catalog_models.append({
            "slug": slug,
            "display_name": slug,
            "description": f"Local MLX model served by oMLX ({ctx // 1024}K context).",
            "default_reasoning_level": thinking if thinking in ("low", "medium", "high", "xhigh") else "high",
            "supported_reasoning_levels": [
                {"effort": lvl, "description": f"{lvl.title()} reasoning effort"}
                for lvl in ("low", "medium", "high", "xhigh")
            ],
            "context_window": ctx,
            "shell_type": "shell_command",
            "visibility": "list",
            "supported_in_api": True,
            "input_modalities": ["text", "image"],
            "supports_reasoning_summaries": False,
        })
    catalog_text = json.dumps({"models": catalog_models}, indent=2) + "\n"

    # Preserve extra tables (e.g. [tui]) if omlx.config.toml already exists
    extra_lines: list[str] = []
    if profile_path.is_file():
        in_owned_table = False
        for line in profile_path.read_text(encoding="utf-8", errors="replace").splitlines():
            stripped = line.strip()
            if stripped.startswith("["):
                in_owned_table = stripped == "[model_providers.omlx]"
                if not in_owned_table:
                    extra_lines.append(line)
                continue
            if in_owned_table:
                continue
            if re.match(r"^(model|model_provider|model_catalog_json|model_reasoning_effort|model_context_window)\s*=", stripped):
                continue
            if stripped:
                extra_lines.append(line)

    owned_lines = [
        f'model = {json.dumps(model)}',
        'model_provider = "omlx"',
        f'model_catalog_json = {json.dumps(str(catalog_path))}',
    ]
    if thinking in ("low", "medium", "high", "xhigh"):
        owned_lines.append(f'model_reasoning_effort = {json.dumps(thinking)}')
    if context_window:
        owned_lines.append(f'model_context_window = {int(context_window)}')
    owned_lines.extend([
        "",
        "[model_providers.omlx]",
        'name = "oMLX"',
        f'base_url = {json.dumps(openai_url)}',
        'env_key = "OMLX_API_KEY"',
    ])
    if extra_lines:
        owned_lines.extend(["", *extra_lines])
    profile_text = "\n".join(owned_lines) + "\n"

    # Warn (never edit) if legacy [profiles.omlx] exists in config.toml
    legacy_warning = None
    base_cfg = codex_home / "config.toml"
    if base_cfg.is_file():
        raw_base = base_cfg.read_text(encoding="utf-8", errors="replace")
        if re.search(r'(?m)^\s*\[profiles\.omlx\]|^\s*profile\s*=\s*"omlx"', raw_base):
            legacy_warning = (
                f"{base_cfg} contains legacy [profiles.omlx] or profile = \"omlx\". "
                "Codex 0.174+ requires removing it before `codex --profile omlx` will start."
            )

    writes = [
        _atomic_write_with_backup(catalog_path, catalog_text, dry_run=dry_run),
        _atomic_write_with_backup(profile_path, profile_text, dry_run=dry_run),
    ]
    return {
        "client": "codex-profile",
        "model": model,
        "profile_path": str(profile_path),
        "catalog_path": str(catalog_path),
        "launch_command": f"OMLX_API_KEY=omlx codex --profile omlx -m {model}",
        "legacy_warning": legacy_warning,
        "dry_run": dry_run,
        "writes": writes,
    }


def _collect_info(manifest: dict[str, Any], *, probe_runtime: bool) -> dict[str, Any]:
    models_dir = _models_dir()
    drafts_dir = _drafts_dir()
    venv = _venv(manifest)

    drafts_present: list[dict[str, Any]] = []
    if drafts_dir.is_dir():
        for item in sorted(drafts_dir.iterdir()):
            if item.is_dir() and (item / "config.json").is_file():
                drafts_present.append({"slug": item.name, "path": str(item)})

    models_info = []
    for entry in manifest["models"]:
        slug = entry["slug"]
        target = models_dir / slug
        models_info.append({
            "slug": slug,
            "alias": SLUG_TO_ALIAS.get(slug, slug),
            "repo": entry["repo"],
            "revision": entry["revision"],
            "context_window": entry.get("context_window", 262144),
            "present": (target / "config.json").is_file(),
            "path": str(target),
        })

    presets_path = ROOT / "profiles" / "studio-presets.json"
    data: dict[str, Any] = {
        "repo_path": str(ROOT),
        "omlx_venv": str(venv),
        "omlx_bin": str(venv / "bin" / "omlx"),
        "models_dir": str(models_dir),
        "drafts_dir": str(drafts_dir),
        "aliases": ALIASES,
        "models": models_info,
        "drafts": drafts_present,
        "servers": _read_json(ROOT / "profiles" / "servers.json"),
        "models_64gb": _read_json(ROOT / "profiles" / "models-64gb.json"),
        "models_36gb": _read_json(ROOT / "profiles" / "models-36gb.json"),
        "studio_presets": _read_json(presets_path) if presets_path.is_file() else {"version": 1, "presets": []},
    }

    if probe_runtime:
        py = venv / "bin" / "python"
        if py.is_file():
            probe_code = (
                "from importlib.metadata import distribution, version; import json, mlx.core as mlx; "
                "from omlx.custom_kernels import native_kernel_status; p=distribution('omlx'); "
                "src=json.loads(p.read_text('direct_url.json') or '{}'); "
                "print(json.dumps({'omlx': p.version, 'revision': src.get('vcs_info', {}).get('commit_id'), "
                "'mlx': mlx.__version__, 'kernels': native_kernel_status()}))"
            )
            try:
                res = subprocess.run([str(py), "-c", probe_code], capture_output=True, text=True, timeout=15, check=True)
                data["runtime"] = json.loads(res.stdout)
            except (OSError, subprocess.SubprocessError, ValueError) as exc:
                data["runtime_error"] = str(exc)
    return data


def _collect_clients(manifest: dict[str, Any], *, default_model: str | None = None) -> dict[str, Any]:
    clients: dict[str, Any] = {}

    # 1. Codex CLI
    codex_bin = _find_binary("codex")
    codex_cfg_path = Path("~/.codex/config.toml").expanduser()
    codex_default = None
    codex_mcp_registered = False
    if codex_cfg_path.is_file():
        raw_codex = codex_cfg_path.read_text(encoding="utf-8", errors="replace")
        codex_mcp_registered = bool(re.search(r"^\s*\[mcp_servers\.alloy\]", raw_codex, flags=re.MULTILINE))
        for line in raw_codex.splitlines():
            m = re.match(r'^\s*model\s*=\s*"([^"]+)"', line)
            if m:
                codex_default = m.group(1)
                break
    clients["codex"] = {
        "id": "codex",
        "display_name": "Codex CLI",
        "binary": codex_bin,
        "installed": codex_bin is not None,
        "version": _binary_version(codex_bin),
        "protocol": "/v1/responses",
        "install_hint": INSTALL_HINTS["codex"],
        "config_paths": [str(codex_cfg_path)],
        "configured": codex_bin is not None,
        "launch_scoped": True,
        "omlx_models": [m["slug"] for m in manifest["models"]],
        "current_default": codex_default,
        "drift": None,
        "mcp_registered": codex_mcp_registered,
        "mcp_config_path": str(codex_cfg_path),
        "mcp_supports_auto": True,
        "note": "Launch-scoped via `omlx launch codex` — never modifies your top-level ~/.codex/config.toml default.",
    }

    # 2. Pi + T3 Code
    pi_bin = _find_binary("pi")
    t3_bin = _find_binary("t3")
    t3_app = _detect_t3_app()
    agent_dir = Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    pi_models_path = agent_dir / "models.json"
    pi_settings_path = agent_dir / "settings.json"
    t3_settings_path = Path(os.getenv("T3_SETTINGS_PATH", "~/.t3/userdata/settings.json")).expanduser()

    pi_omlx_models: list[str] = []
    pi_default: str | None = None
    pi_thinking: str | None = None
    if pi_models_path.is_file():
        try:
            pi_m = _read_json(pi_models_path)
            pi_omlx_models = [m["id"] for m in pi_m.get("providers", {}).get("omlx", {}).get("models", []) if "id" in m]
        except ValueError:
            pass
    if pi_settings_path.is_file():
        try:
            pi_s = _read_json(pi_settings_path)
            prov = pi_s.get("defaultProvider")
            mod = pi_s.get("defaultModel")
            pi_default = f"{prov}/{mod}" if prov and mod else mod
            pi_thinking = pi_s.get("defaultThinkingLevel")
        except ValueError:
            pass

    t3_pi_enabled = False
    t3_pi_models: list[str] = []
    if t3_settings_path.is_file():
        try:
            t3_cfg = _read_json(t3_settings_path)
            pi_inst = t3_cfg.get("providerInstances", {}).get("pi", {})
            t3_pi_enabled = bool(pi_inst.get("enabled"))
            t3_pi_models = list(pi_inst.get("customModels") or [])
        except ValueError:
            pass

    pi_drift = None
    if default_model and pi_default and pi_default != f"omlx/{default_model}":
        pi_drift = f"Configured for {pi_default}; server default is {default_model}."

    # T3 Code inherits all models registered in ~/.pi/agent/models.json whenever providerInstances.pi.enabled is true.
    effective_t3_models = list(dict.fromkeys([
        *t3_pi_models,
        *([f"omlx/{m}" for m in pi_omlx_models] if t3_pi_enabled else []),
    ]))

    clients["pi"] = {
        "id": "pi",
        "display_name": "Pi + T3 Code",
        "binary": pi_bin,
        "installed": pi_bin is not None,
        "version": _binary_version(pi_bin),
        "protocol": "/v1/chat/completions",
        "install_hint": INSTALL_HINTS["pi"],
        "t3_install_hint": INSTALL_HINTS["t3"],
        "t3_app": t3_app,
        "t3_binary": t3_bin,
        "t3_installed": bool(t3_app or t3_bin),
        "t3_pi_enabled": t3_pi_enabled,
        "t3_pi_models": effective_t3_models,
        "config_paths": [str(pi_models_path), str(pi_settings_path), str(t3_settings_path)],
        "configured": bool(pi_omlx_models),
        "omlx_models": pi_omlx_models,
        "current_default": pi_default,
        "current_thinking": pi_thinking,
        "drift": pi_drift,
        "mcp_registered": False,
        "mcp_config_path": None,
        "mcp_supports_auto": False,
        "install_steps": [
            "1. Install T3 Code desktop app (or CLI `t3`) on macOS.",
            "2. Install the Pi coding agent harness: `npm install -g @earendil-works/pi-coding-agent`",
            "3. Click Configure (or run `uv run alloy pi --configure-t3`) to register local oMLX models in `~/.pi/agent/` and enable the `pi` provider in `~/.t3/userdata/settings.json`.",
            "4. Restart or reload T3 Code and pick `Pi -> omlx/qwen4-35b-oq6e-mtp` (1M context, high thinking).",
        ],
    }

    # 3. OpenCode
    oc_bin = _find_binary("opencode")
    oc_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
    oc_omlx_models: list[str] = []
    oc_default: str | None = None
    oc_mcp_registered = False
    if oc_path.is_file():
        try:
            oc_cfg = _read_json(oc_path)
            oc_default = oc_cfg.get("model")
            oc_omlx_models = list(oc_cfg.get("provider", {}).get("omlx", {}).get("models", {}).keys())
            oc_mcp_registered = isinstance(oc_cfg.get("mcp", {}).get("alloy"), dict)
        except ValueError:
            pass
    clients["opencode"] = {
        "id": "opencode",
        "display_name": "OpenCode",
        "binary": oc_bin,
        "installed": oc_bin is not None,
        "version": _binary_version(oc_bin),
        "protocol": "/v1/chat/completions",
        "install_hint": INSTALL_HINTS["opencode"],
        "config_paths": [str(oc_path)],
        "configured": bool(oc_omlx_models),
        "omlx_models": oc_omlx_models,
        "current_default": oc_default,
        "drift": None,
        "mcp_registered": oc_mcp_registered,
        "mcp_config_path": str(oc_path),
        "mcp_supports_auto": True,
        "note": "Adds/updates provider.omlx cleanly; preserves your existing default model unless 'Make default' is checked.",
    }

    # 4. Claude Code
    claude_bin = _find_binary("claude")
    claude_json_path = Path(os.getenv("CLAUDE_CONFIG_PATH", "~/.claude.json")).expanduser()
    claude_mcp_registered = False
    if claude_json_path.is_file():
        try:
            c_cfg = _read_json(claude_json_path)
            claude_mcp_registered = isinstance(c_cfg.get("mcpServers", {}).get("alloy"), dict)
        except ValueError:
            pass
    clients["claude"] = {
        "id": "claude",
        "display_name": "Claude Code",
        "binary": claude_bin,
        "installed": claude_bin is not None,
        "version": _binary_version(claude_bin),
        "protocol": "/v1/messages",
        "install_hint": INSTALL_HINTS["claude"],
        "config_paths": [str(claude_json_path)],
        "configured": claude_bin is not None,
        "launch_scoped": True,
        "omlx_models": [m["slug"] for m in manifest["models"]],
        "current_default": None,
        "drift": None,
        "mcp_registered": claude_mcp_registered,
        "mcp_config_path": str(claude_json_path),
        "mcp_supports_auto": True,
        "drift": None,
        "note": "Uses Anthropic /v1/messages via `omlx launch claude` (disables LSP tool to preserve KV prefix cache; sets auto-compact window for 100K-1M).",
    }

    return {"clients": clients}


def _build_command(
    manifest: dict[str, Any],
    *,
    client: str,
    model: str,
    thinking: str = "high",
    context_window: int = 1048576,
    base_url: str = "http://127.0.0.1:8000",
    opus_model: str | None = None,
    sonnet_model: str | None = None,
    haiku_model: str | None = None,
    cross_session: bool = False,
    cwd: str | None = None,
) -> dict[str, Any]:
    root_url, _, port = _normalize_urls(base_url)
    omlx_bin = str(_venv(manifest) / "bin" / "omlx")
    if not Path(omlx_bin).is_file():
        omlx_bin = "omlx"

    env: dict[str, str] = {}
    raw_shell = ""

    if client == "codex":
        argv = [omlx_bin, "launch", "codex", "--model", model, "--port", str(port)]
        if cwd:
            argv.extend(["--", "-C", cwd])
        shell = shlex.join(argv)
        raw_shell = shell
    elif client == "pi":
        pi_bin = _find_binary("pi") or "pi"
        argv = [pi_bin, "--model", f"omlx/{model}", "--thinking", thinking]
        shell = shlex.join(argv)
        raw_shell = shell
    elif client == "opencode":
        oc_bin = _find_binary("opencode") or "opencode"
        argv = [oc_bin, "--model", f"omlx/{model}"]
        shell = shlex.join(argv)
        raw_shell = shell
    elif client == "claude":
        argv = [omlx_bin, "launch", "claude", "--model", model, "--port", str(port)]
        if opus_model:
            argv.extend(["--opus", opus_model])
        if sonnet_model:
            argv.extend(["--sonnet", sonnet_model])
        if haiku_model:
            argv.extend(["--haiku", haiku_model])
        if cross_session:
            argv.append("--cross-session")
        shell = shlex.join(argv)

        claude_bin = _find_binary("claude") or "claude"
        env = {
            "ANTHROPIC_BASE_URL": root_url,
            "ANTHROPIC_AUTH_TOKEN": os.getenv("OMLX_API_KEY", "omlx"),
            "ANTHROPIC_API_KEY": "",
            "ANTHROPIC_MODEL": model,
            "ANTHROPIC_DEFAULT_OPUS_MODEL": opus_model or model,
            "ANTHROPIC_DEFAULT_SONNET_MODEL": sonnet_model or model,
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": haiku_model or model,
            "CLAUDE_CODE_SUBAGENT_MODEL": haiku_model or sonnet_model or opus_model or model,
            "CLAUDE_CODE_ATTRIBUTION_HEADER": "0",
            "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
            "API_TIMEOUT_MS": "3000000",
            "CLAUDE_CODE_MAX_CONTEXT_TOKENS": str(context_window),
        }
        if 100_000 <= context_window <= 1_000_000:
            env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = str(context_window)
        if not cross_session:
            env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env_prefix = " ".join(f"{k}={shlex.quote(v)}" for k, v in env.items())
        raw_shell = (
            f"{env_prefix} {shlex.quote(claude_bin)} --disallowedTools LSP "
            "--settings '{\"useAutoModeDuringPlan\":false}'"
        )
    else:
        raise ValueError(f"Unsupported client: {client}")

    return {
        "client": client,
        "argv": argv,
        "env": env,
        "shell": shell,
        "raw_shell": raw_shell,
        "cwd": cwd,
    }


def _classify_special_token(text: str) -> str:
    if text in ("<|im_start|>", "<|im_end|>", "<|start|>", "<|end|>", "<|message|>", "<|channel|>"):
        return "role"
    if "think" in text:
        return "think"
    if "tool" in text or "function" in text or "parameter" in text:
        return "tool"
    if any(k in text for k in ("vision", "image", "video", "audio")):
        return "media"
    if any(k in text for k in ("endoftext", "eos", "pad", "eot")):
        return "eos"
    return "other"


def _run_template_worker(manifest: dict[str, Any]) -> None:
    """Persistent NDJSON worker for exact chat template inspection and reference tokenization."""
    venv_dir = _venv(manifest)
    omlx_python = venv_dir / "bin" / "python"
    if omlx_python.is_file() and Path(sys.prefix).resolve() != venv_dir.resolve():
        env = dict(os.environ)
        existing_pp = env.get("PYTHONPATH", "")
        env["PYTHONPATH"] = f"{ROOT}{os.pathsep}{existing_pp}" if existing_pp else str(ROOT)
        os.execvpe(str(omlx_python), [str(omlx_python), "-m", "codex_mlx.studio", "template-worker"], env)

    from transformers import AutoTokenizer  # type: ignore[import-untyped]

    models_dir = _models_dir()
    cache: OrderedDict[tuple[str, bool], dict[str, Any]] = OrderedDict()

    def _model_path(model_id: str) -> Path:
        p = Path(model_id).expanduser()
        if p.is_dir():
            return p
        return models_dir / model_id

    def _detect_source(model_dir: Path) -> tuple[str, str | None, str]:
        tok_cfg_path = model_dir / "tokenizer_config.json"
        tok_cfg = _read_json(tok_cfg_path) if tok_cfg_path.is_file() else {}
        enc_files = sorted(model_dir.glob("encoding_*.py"))
        if enc_files and tok_cfg.get("auto_map"):
            return "python_segments", str(enc_files[0]), enc_files[0].read_text(encoding="utf-8", errors="replace")
        jinja_path = model_dir / "chat_template.jinja"
        if jinja_path.is_file():
            return "jinja_file", str(jinja_path), jinja_path.read_text(encoding="utf-8", errors="replace")
        ct = tok_cfg.get("chat_template")
        if isinstance(ct, str) and ct.strip():
            return "jinja_config", str(tok_cfg_path), ct
        return "unknown", None, ""

    def _load_bundle(model_id: str, trust_remote_code: bool) -> dict[str, Any]:
        key = (model_id, bool(trust_remote_code))
        if key in cache:
            cache.move_to_end(key)
            return cache[key]
        model_dir = _model_path(model_id)
        if not model_dir.is_dir():
            raise FileNotFoundError(f"Model directory not found: {model_dir}")
        kind, source_path, source = _detect_source(model_dir)
        tok = AutoTokenizer.from_pretrained(str(model_dir), trust_remote_code=trust_remote_code)

        encoder_obj = None
        kwargs_supported: list[str] = []
        if kind == "python_segments" and source_path:
            if not trust_remote_code:
                raise PermissionError("Python segment encoder requires trust_remote_code=true")
            mod_name = Path(source_path).stem
            if str(model_dir) not in sys.path:
                sys.path.insert(0, str(model_dir))
            mod = importlib.import_module(mod_name)
            enc_cls = getattr(mod, "Qwen4ChatEncoder", None)
            if enc_cls is not None:
                encoder_obj = enc_cls(tok)
                sig = inspect.signature(encoder_obj.encode)
                kwargs_supported = [
                    p for p in sig.parameters
                    if p not in ("messages", "tools", "self")
                ]
        else:
            # Scan Jinja source for common template kwargs
            found = set(re.findall(r"\b(enable_thinking|reasoning_effort|preserve_thinking|add_generation_prompt|tools|xml_tools)\b", source))
            kwargs_supported = sorted(found)

        special_map: dict[int, tuple[str, str]] = {}
        added = getattr(tok, "added_tokens_decoder", {}) or {}
        for tid, obj in added.items():
            txt = getattr(obj, "content", str(obj))
            is_sp = bool(getattr(obj, "special", False))
            if is_sp or (txt.startswith("<") and txt.endswith(">")):
                special_map[int(tid)] = (txt, _classify_special_token(txt))
        if hasattr(tok, "special_tokens_map"):
            pass

        bundle = {
            "kind": kind,
            "source_path": source_path,
            "source": source,
            "tokenizer": tok,
            "tokenizer_class": type(tok).__name__,
            "encoder": encoder_obj,
            "kwargs_supported": kwargs_supported,
            "special_map": special_map,
            "eos": getattr(tok, "eos_token", None),
        }
        cache[key] = bundle
        while len(cache) > 2:
            cache.popitem(last=False)
        return bundle

    def _decode_one(tok: Any, tid: int, special_map: dict[int, tuple[str, str]]) -> str:
        if tid in special_map:
            return special_map[tid][0]
        try:
            return tok.decode([tid], skip_special_tokens=False)
        except Exception:
            return f"<{tid}>"

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id: Any = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            op = req.get("op")
            model_id = req["model"]
            trust = bool(req.get("trust_remote_code", False))

            if op == "inspect":
                model_dir = _model_path(model_id)
                kind, source_path, source = _detect_source(model_dir)
                requires_trust = kind == "python_segments" and not trust
                if requires_trust:
                    _emit({
                        "id": req_id,
                        "ok": True,
                        "kind": kind,
                        "source_path": source_path,
                        "source": source,
                        "tokenizer_class": "requires_trust_remote_code",
                        "requires_trust_remote_code": True,
                        "special_tokens": [],
                        "kwargs_supported": ["enable_thinking", "reasoning_effort", "preserve_thinking"],
                        "eos": "<|im_end|>",
                    })
                    continue
                bundle = _load_bundle(model_id, trust)
                special_tokens = [
                    {"id": tid, "text": txt, "category": cat}
                    for tid, (txt, cat) in sorted(bundle["special_map"].items())
                ]
                _emit({
                    "id": req_id,
                    "ok": True,
                    "kind": bundle["kind"],
                    "source_path": bundle["source_path"],
                    "source": bundle["source"],
                    "tokenizer_class": bundle["tokenizer_class"],
                    "requires_trust_remote_code": False,
                    "special_tokens": special_tokens,
                    "kwargs_supported": bundle["kwargs_supported"],
                    "eos": bundle["eos"],
                })
            elif op == "render":
                bundle = _load_bundle(model_id, trust)
                tok = bundle["tokenizer"]
                messages = req.get("messages") or []
                tools = req.get("tools") or None
                kwargs = dict(req.get("kwargs") or {})
                add_gen = bool(req.get("add_generation_prompt", True))
                warnings: list[str] = []

                if kwargs.get("enable_thinking") is False and kwargs.get("reasoning_effort"):
                    warnings.append("reasoning_effort ignored when enable_thinking=false")

                segments_out: list[dict[str, Any]] = []
                ids: list[int] = []
                special_mask: list[bool] = []
                categories: list[str | None] = []
                special_map = bundle["special_map"]

                if bundle["encoder"] is not None:
                    enc = bundle["encoder"]
                    sig = inspect.signature(enc.encode)
                    valid_kw = {k: v for k, v in kwargs.items() if k in sig.parameters}
                    ignored_kw = sorted(set(kwargs) - set(valid_kw))
                    if ignored_kw:
                        warnings.append(f"Ignored unsupported kwargs: {', '.join(ignored_kw)}")
                    segs = enc.encode(messages, tools, add_generation_prompt=add_gen, **valid_kw)
                    cursor = 0
                    for seg in segs:
                        seg_ids = tok.tokenize_segment(seg.text, allow_special=seg.allow_special)
                        segments_out.append({
                            "start": cursor,
                            "end": cursor + len(seg_ids),
                            "allow_special": bool(seg.allow_special),
                            "tag": str(getattr(seg, "tag", "")),
                        })
                        for tid in seg_ids:
                            is_sp = bool(seg.allow_special and tid in special_map)
                            ids.append(int(tid))
                            special_mask.append(is_sp)
                            categories.append(special_map[tid][1] if is_sp else None)
                        cursor += len(seg_ids)
                else:
                    rendered = tok.apply_chat_template(
                        messages,
                        tools=tools,
                        tokenize=False,
                        add_generation_prompt=add_gen,
                        **kwargs,
                    )
                    ids = [int(t) for t in tok.encode(rendered, add_special_tokens=False)]
                    for tid in ids:
                        is_sp = tid in special_map
                        special_mask.append(is_sp)
                        categories.append(special_map[tid][1] if is_sp else None)
                    segments_out.append({"start": 0, "end": len(ids), "allow_special": True, "tag": "jinja"})

                token_strs = [_decode_one(tok, tid, special_map) for tid in ids]
                _emit({
                    "id": req_id,
                    "ok": True,
                    "ids": ids,
                    "token_strs": token_strs,
                    "segments": segments_out,
                    "special_mask": special_mask,
                    "categories": categories,
                    "count": len(ids),
                    "warnings": warnings,
                })
            else:
                _emit({"id": req_id, "ok": False, "error": f"Unknown op: {op}"})
        except Exception as exc:
            _emit({"id": req_id, "ok": False, "error": str(exc)})


def configure_mcp(
    *,
    client: str,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
) -> dict[str, Any]:
    """Safely upsert ONLY the `alloy` MCP server entry in OpenCode, Claude Code, or Codex CLI."""
    root_url, _, _ = _normalize_urls(base_url)
    repo_str = str(ROOT)

    if client == "opencode":
        config_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
        existing = _read_json(config_path) if config_path.is_file() else {}
        updated = json.loads(json.dumps(existing))
        updated.setdefault("mcp", {})
        # OpenCode documented local MCP schema: type="local", command=[...], environment={...}
        updated["mcp"]["alloy"] = {
            "type": "local",
            "command": ["uv", "run", "--directory", repo_str, "alloy", "mcp"],
            "environment": {"OMLX_BASE_URL": root_url},
            "enabled": True,
        }
        write_info = _atomic_write_with_backup(config_path, json.dumps(updated, indent=2) + "\n", dry_run=dry_run)
        return {"client": "opencode-mcp", "dry_run": dry_run, "writes": [write_info]}

    if client == "claude":
        config_path = Path(os.getenv("CLAUDE_CONFIG_PATH", "~/.claude.json")).expanduser()
        existing = _read_json(config_path) if config_path.is_file() else {}
        updated = json.loads(json.dumps(existing))
        updated.setdefault("mcpServers", {})
        updated["mcpServers"]["alloy"] = {
            "type": "stdio",
            "command": "uv",
            "args": ["run", "--directory", repo_str, "alloy", "mcp"],
            "env": {"OMLX_BASE_URL": root_url},
        }
        write_info = _atomic_write_with_backup(config_path, json.dumps(updated, indent=2) + "\n", dry_run=dry_run)
        return {"client": "claude-mcp", "dry_run": dry_run, "writes": [write_info]}

    if client == "codex":
        import tomllib

        codex_home = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
        config_path = codex_home / "config.toml"
        before = config_path.read_text(encoding="utf-8") if config_path.is_file() else ""
        if before.strip():
            # Verify input TOML parses cleanly before touching it
            tomllib.loads(before)

        # Line-by-line TOML section filter: removes ONLY [mcp_servers.alloy] and [mcp_servers.alloy.env]
        # (including quoted/indented forms), never touching other tables or top-level keys like `model`.
        def _is_alloy_table(header: str) -> bool:
            stripped = header.strip()
            if not (stripped.startswith("[") and stripped.endswith("]") and not stripped.startswith("[[")):
                return False
            try:
                parsed = tomllib.loads(f"{stripped}\n_k = 1\n")
            except tomllib.TOMLDecodeError:
                return False
            mcp = parsed.get("mcp_servers")
            return isinstance(mcp, dict) and "alloy" in mcp

        kept_lines: list[str] = []
        skipping = False
        for line in before.splitlines(keepends=True):
            s = line.strip()
            if s.startswith("[") and not s.startswith("#"):
                skipping = _is_alloy_table(s)
            if not skipping:
                kept_lines.append(line)

        cleaned = "".join(kept_lines).rstrip()
        block = (
            "[mcp_servers.alloy]\n"
            'command = "uv"\n'
            f'args = ["run", "--directory", {json.dumps(repo_str)}, "alloy", "mcp"]\n\n'
            "[mcp_servers.alloy.env]\n"
            f'OMLX_BASE_URL = {json.dumps(root_url)}\n'
        )
        after = (cleaned + "\n\n" + block) if cleaned else block
        # Validate resulting TOML before ever writing to disk!
        parsed_after = tomllib.loads(after)
        assert "alloy" in parsed_after.get("mcp_servers", {}), "Updated TOML missing mcp_servers.alloy"
        write_info = _atomic_write_with_backup(config_path, after, dry_run=dry_run)
        return {"client": "codex-mcp", "dry_run": dry_run, "writes": [write_info]}

    raise ValueError(f"Auto MCP registration is not supported for client: {client}")


EXPECTED_MCP_TOOLS = {
    "alloy_status",
    "alloy_list_models",
    "alloy_load_model",
    "alloy_unload_model",
    "alloy_set_default_model",
    "alloy_apply_suggested_specs",
    "alloy_search_hf_models",
    "alloy_download_hf_model",
    "alloy_quick_test",
}


def verify_mcp(*, base_url: str = "http://127.0.0.1:8000") -> dict[str, Any]:
    """Run a live stdio JSON-RPC handshake (`initialize`, `notifications/initialized`, `tools/list`, `alloy_status`)."""
    root_url, _, _ = _normalize_urls(base_url)
    env = os.environ.copy()
    env["OMLX_BASE_URL"] = root_url
    env["PYTHONPATH"] = str(ROOT)
    requests = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "alloy-verify", "version": "1.0"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "alloy_status", "arguments": {}}},
    ]
    payload = "\n".join(json.dumps(r) for r in requests) + "\n"
    t0 = time.monotonic()
    proc = subprocess.run(
        [sys.executable, "-m", "codex_mlx.mcp_server"],
        input=payload,
        capture_output=True,
        text=True,
        env=env,
        timeout=12,
        check=False,
    )
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    responses: dict[int, dict[str, Any]] = {}
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
            if "id" in obj:
                responses[obj["id"]] = obj
        except ValueError:
            pass
    tools = responses.get(2, {}).get("result", {}).get("tools", [])
    tool_names = [t.get("name") for t in tools if isinstance(t, dict) and t.get("name")]
    tool_specs = [
        {
            "name": t.get("name", ""),
            "description": t.get("description", ""),
            "input_schema": t.get("inputSchema") or {},
        }
        for t in tools
        if isinstance(t, dict) and t.get("name")
    ]
    missing_tools = sorted(EXPECTED_MCP_TOOLS - set(tool_names))
    status_call = responses.get(3, {}).get("result")
    status_error_text = None
    status_output = None
    if isinstance(status_call, dict):
        parts = [c.get("text", "") for c in status_call.get("content", []) if isinstance(c, dict)]
        joined = "\n".join(p for p in parts if p).strip()
        if status_call.get("isError"):
            status_error_text = joined or "alloy_status returned an error"
        else:
            status_output = joined
    has_status_reply = (
        isinstance(status_call, dict)
        and not status_call.get("isError", False)
        and bool(status_call.get("content"))
    )
    ok = proc.returncode == 0 and bool(responses.get(1, {}).get("result")) and not missing_tools and has_status_reply
    err_msg = None
    if not ok:
        if status_error_text:
            err_msg = status_error_text
        elif missing_tools:
            err_msg = f"Missing expected MCP tools: {', '.join(missing_tools)}"
        else:
            err_msg = proc.stderr.strip() or f"MCP verification failed (exit {proc.returncode})"
    return {
        "ok": ok,
        "tool_count": len(tool_names),
        "tools": tool_names,
        "tool_specs": tool_specs,
        "elapsed_ms": elapsed_ms,
        "status_output": status_output,
        "base_url": root_url,
        "error": err_msg,
    }


def add_studio_subparser(subparsers: Any, manifest: dict[str, Any]) -> None:
    """Register `codex-mlx studio ...` subcommands."""
    studio = subparsers.add_parser("studio", help="JSON bridge for CodexMLX Studio macOS app")
    sc = studio.add_subparsers(dest="studio_command", required=True)

    info = sc.add_parser("info", help="Return manifest, profiles, drafts, and paths as JSON")
    info.add_argument("--probe-runtime", action="store_true")
    info.add_argument("--json", action="store_true", default=True)
    info.set_defaults(studio_run=lambda a: _emit(_envelope_ok(_collect_info(manifest, probe_runtime=a.probe_runtime))))

    clients = sc.add_parser("clients", help="Inspect Codex, Pi/T3, OpenCode, and Claude Code status")
    clients.add_argument("--default-model", default=None)
    clients.add_argument("--json", action="store_true", default=True)
    clients.set_defaults(studio_run=lambda a: _emit(_envelope_ok(_collect_clients(manifest, default_model=a.default_model))))

    cfg = sc.add_parser("configure", help="Safely configure Pi (+T3), OpenCode, or Codex profile (supports --dry-run)")
    cfg.add_argument("client", choices=("pi", "opencode", "codex-profile"))
    cfg.add_argument("--model", required=True)
    cfg.add_argument("--thinking", default="high")
    cfg.add_argument("--context", type=int, default=None)
    cfg.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cfg.add_argument("--make-default", action="store_true")
    cfg.add_argument("--t3", action="store_true")
    cfg.add_argument("--dry-run", action="store_true")
    cfg.add_argument("--json", action="store_true", default=True)

    def _run_cfg(a: argparse.Namespace) -> None:
        model_slug = ALIASES.get(a.model, a.model)
        if a.client == "pi":
            res = configure_pi(
                manifest,
                model=model_slug,
                thinking=a.thinking,
                base_url=a.base_url,
                configure_t3=a.t3,
                make_default=a.make_default,
                dry_run=a.dry_run,
            )
        elif a.client == "codex-profile":
            res = configure_codex_profile(
                manifest,
                model=model_slug,
                thinking=a.thinking,
                context_window=a.context,
                base_url=a.base_url,
                dry_run=a.dry_run,
            )
        else:
            res = configure_opencode(
                manifest,
                model=model_slug,
                context_window=a.context,
                base_url=a.base_url,
                make_default=a.make_default,
                dry_run=a.dry_run,
            )
        _emit(_envelope_ok(res))

    cfg.set_defaults(studio_run=_run_cfg)

    mcp_cfg = sc.add_parser("configure-mcp", help="Safely register Alloy MCP in OpenCode, Claude Code, or Codex CLI")
    mcp_cfg.add_argument("client", choices=("opencode", "claude", "codex"))
    mcp_cfg.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    mcp_cfg.add_argument("--dry-run", action="store_true")
    mcp_cfg.add_argument("--json", action="store_true", default=True)
    mcp_cfg.set_defaults(studio_run=lambda a: _emit(_envelope_ok(configure_mcp(client=a.client, base_url=a.base_url, dry_run=a.dry_run))))

    mcp_ver = sc.add_parser("verify-mcp", help="Verify Alloy stdio MCP server handshake and alloy_status tool")
    mcp_ver.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    mcp_ver.add_argument("--json", action="store_true", default=True)
    def _run_verify_mcp(a: argparse.Namespace) -> None:
        res = verify_mcp(base_url=a.base_url)
        _emit(_envelope_ok(res))
        if not res["ok"]:
            raise SystemExit(1)

    mcp_ver.set_defaults(studio_run=_run_verify_mcp)

    cmd = sc.add_parser("command", help="Build exact launch command and env for a client")
    cmd.add_argument("client", choices=("codex", "pi", "opencode", "claude"))
    cmd.add_argument("--model", required=True)
    cmd.add_argument("--thinking", default="high")
    cmd.add_argument("--context", type=int, default=1048576)
    cmd.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cmd.add_argument("--opus", default=None)
    cmd.add_argument("--sonnet", default=None)
    cmd.add_argument("--haiku", default=None)
    cmd.add_argument("--cross-session", action="store_true")
    cmd.add_argument("--cwd", default=None)
    cmd.add_argument("--json", action="store_true", default=True)

    def _run_cmd(a: argparse.Namespace) -> None:
        model_slug = ALIASES.get(a.model, a.model)
        res = _build_command(
            manifest,
            client=a.client,
            model=model_slug,
            thinking=a.thinking,
            context_window=a.context,
            base_url=a.base_url,
            opus_model=ALIASES.get(a.opus, a.opus) if a.opus else None,
            sonnet_model=ALIASES.get(a.sonnet, a.sonnet) if a.sonnet else None,
            haiku_model=ALIASES.get(a.haiku, a.haiku) if a.haiku else None,
            cross_session=a.cross_session,
            cwd=a.cwd,
        )
        _emit(_envelope_ok(res))

    cmd.set_defaults(studio_run=_run_cmd)

    worker = sc.add_parser("template-worker", help="Persistent NDJSON tokenizer/template worker")
    worker.set_defaults(studio_run=lambda _a: _run_template_worker(manifest))

    def _dispatch(args: argparse.Namespace) -> None:
        try:
            args.studio_run(args)
        except Exception as exc:
            _emit(_envelope_err(type(exc).__name__, str(exc)))
            raise SystemExit(1) from exc

    studio.set_defaults(run=_dispatch)


def main(argv: list[str] | None = None) -> int:
    manifest = _read_json(ROOT / "locks" / "manifest.json")
    parser = argparse.ArgumentParser(prog="codex-mlx-studio-bridge")
    sub = parser.add_subparsers(dest="top", required=True)
    add_studio_subparser(sub, manifest)
    args = parser.parse_args(["studio", *(argv if argv is not None else sys.argv[1:])])
    args.run(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
