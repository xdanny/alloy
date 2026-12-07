"""JSON harness sync, MCP setup/verification, and prompt template helpers for Alloy."""

from __future__ import annotations

import argparse
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
from http.client import HTTPException
import importlib
import inspect
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib
from typing import Any
from urllib.error import URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

from alloy.cli import _ALLOY_KEY_PREFIX, _is_loopback_host, resolve_local_api_key

BRIDGE_VERSION = 1
_PLACEHOLDER_API_KEY = "omlx-local"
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
    "t3": "Install T3 Code for macOS (https://t3.chat / T3 Code app) + `npm install -g @earendil-works/pi-coding-agent`, then run `uv run alloy pi --configure-t3`",
}

NPM_CLIENT_PACKAGES = {
    "pi": "@earendil-works/pi-coding-agent",
    "codex": "@openai/codex",
    "opencode": "opencode-ai",
    "claude": "@anthropic-ai/claude-code",
}

_SEMVER = re.compile(
    r"(?<![\w.])v?"
    r"((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)"
    r"(?![\w-]|\.[\w.])"
)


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


def _is_loopback_url(url: str) -> bool:
    return _is_loopback_host(urlparse(url).hostname or "")


def _is_managed_local_key(value: Any) -> bool:
    return isinstance(value, str) and value.startswith(_ALLOY_KEY_PREFIX)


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
        try:
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
        except OSError:
            continue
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
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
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
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        pass
    return None


def _parse_semver(raw: str | None) -> str | None:
    match = _SEMVER.search(raw or "")
    return match.group(1) if match else None


def _compare_versions(installed: str | None, latest: str | None) -> bool:
    installed = _parse_semver(installed)
    latest = _parse_semver(latest)
    if installed is None or latest is None:
        return False
    try:
        installed_core = tuple(map(int, installed.split("-", 1)[0].split(".")))
        latest_core = tuple(map(int, latest.split("-", 1)[0].split(".")))
        return latest_core > installed_core
    except ValueError:
        return False


def _update_command(client_id: str, binary: str | None) -> str | None:
    if client_id not in NPM_CLIENT_PACKAGES:
        return None

    parts: tuple[str, ...] = ()
    if binary:
        path = Path(binary)
        try:
            path = path.resolve()
        except (OSError, RuntimeError):
            pass
        parts = path.parts

    npm_command = f"npm install -g {NPM_CLIENT_PACKAGES[client_id]}@latest"
    if "node_modules" in parts:
        return npm_command
    if client_id == "claude":
        return "claude update"
    if "Cellar" in parts or "Caskroom" in parts:
        return f"brew upgrade {client_id}"
    if client_id == "opencode":
        return "opencode upgrade"
    return npm_command


def check_client_updates(*, clients: list[str] | None = None, timeout: float = 3.0) -> dict[str, Any]:
    """Check installed CLI versions against npm without inspecting harness configuration."""
    requested = BINARY_CANDIDATES if clients is None else clients
    client_ids = [cid for cid in dict.fromkeys(requested) if cid in BINARY_CANDIDATES]

    def check(client_id: str) -> dict[str, Any]:
        binary = _find_binary(client_id)
        installed = _parse_semver(_binary_version(binary))
        result = {
            "id": client_id,
            "installed_version": installed,
            "latest_version": None,
            "update_available": False,
            "update_command": _update_command(client_id, binary),
            "status": "not_installed",
            "note": None,
        }
        if client_id == "t3":
            if binary is None and _detect_t3_app() is None:
                return result
            return {**result, "status": "app_managed", "note": "Updates via T3 Code app"}
        if binary is None:
            return result

        result["status"] = "unavailable"
        request = Request(
            f"https://registry.npmjs.org/{NPM_CLIENT_PACKAGES[client_id]}/latest",
            headers={"Accept": "application/json"},
        )
        try:
            with urlopen(request, timeout=timeout) as response:
                payload = json.load(response)
        except (OSError, HTTPException, ValueError, OverflowError, RecursionError):
            return result

        version = payload.get("version") if isinstance(payload, dict) else None
        latest = _parse_semver(version) if isinstance(version, str) else None
        if latest is not None:
            result["latest_version"] = latest
            if installed is not None:
                update_available = _compare_versions(installed, latest)
                result["update_available"] = update_available
                result["status"] = "update_available" if update_available else "up_to_date"
        return result

    with ThreadPoolExecutor(max_workers=4) as executor:
        pending = {cid: executor.submit(check, cid) for cid in client_ids if cid != "t3"}
        t3_update = check("t3") if "t3" in client_ids else None
        updates = {cid: t3_update if cid == "t3" else pending[cid].result() for cid in client_ids}

    return {"updates": updates, "checked_at": int(time.time())}


def _detect_t3_app() -> str | None:
    apps = Path("/Applications")
    if apps.is_dir():
        for entry in sorted(apps.iterdir()):
            if entry.name.startswith("T3 Code") and entry.suffix == ".app":
                return str(entry)
    return None


def compute_hardware_serve_defaults() -> dict[str, Any]:
    """Return hardware-proportional oMLX memory guard (~75% physical RAM) and cache sizes."""
    physical_gb = 64.0
    if platform.system() == "Darwin":
        try:
            res = subprocess.run(
                ["sysctl", "-n", "hw.memsize"],
                capture_output=True,
                text=True,
                timeout=3,
                check=True,
            )
            mem_bytes = int(res.stdout.strip())
            if mem_bytes > 0:
                physical_gb = round(mem_bytes / (1024**3), 1)
        except (OSError, subprocess.SubprocessError, ValueError):
            pass
    auto_guard_gb = max(8, int(math.floor(physical_gb * 0.75)))
    if physical_gb <= 38.0:
        hot_cache, ssd_cache = "2GB", "32GB"
    elif physical_gb <= 72.0:
        hot_cache, ssd_cache = "4GB", "64GB"
    else:
        hot_cache, ssd_cache = "8GB", "64GB"
    return {
        "physical_gb": physical_gb,
        "auto_guard_gb": auto_guard_gb,
        "hot_cache_max_size": hot_cache,
        "ssd_cache_max_size": ssd_cache,
    }


def _atomic_write_text(path: Path, content: str) -> None:
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.fchmod(handle.fileno(), 0o600)
            handle.write(content)
        os.replace(tmp_name, path)
    finally:
        Path(tmp_name).unlink(missing_ok=True)


def _redact_api_keys(content: str | None) -> str | None:
    if content is None:
        return None
    return re.sub(
        r'("apiKey"\s*:\s*)"((?:[^"\\]|\\.)*)"',
        lambda match: match[0] if match[2] == _PLACEHOLDER_API_KEY else f'{match[1]}"<redacted>"',
        content,
    )


def _atomic_write_with_backup(
    path: Path, before: str | None, content: str, *, dry_run: bool, private_json: bool = False,
) -> dict[str, Any]:
    pre_backup = Path(f"{path}.pre-alloy.bak")
    rolling_backup = Path(f"{path}.alloy.bak")
    backup = str(rolling_backup) if before is not None and before != content else None
    if not dry_run:
        if before != content:
            path.parent.mkdir(parents=True, exist_ok=True)
            if before is not None:
                for target in (pre_backup, rolling_backup):
                    if target == rolling_backup or not target.exists():
                        if private_json:
                            _atomic_write_text(target, before)
                        else:
                            shutil.copy2(path, target)
            _atomic_write_text(path, content)
        if private_json:
            for target in (path, pre_backup, rolling_backup):
                if target.exists():
                    target.chmod(0o600)
    return {
        "path": str(path),
        "before": _redact_api_keys(before) if private_json else before,
        "after": _redact_api_keys(content) if private_json else content,
        "backup": backup,
        "pre_backup": str(pre_backup) if pre_backup.exists() else None,
        "changed": before != content,
    }


class ConfigurationPreviewChanged(ValueError):
    def __init__(self) -> None:
        super().__init__("Configuration or catalog changed since preview — review changes again.")


def _config_bytes(path: Path) -> bytes | None:
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


class _ConfigurationPlan:
    def __init__(self, *, dry_run: bool, expected_hash: str | None) -> None:
        self.dry_run = dry_run
        self.expected_hash = None if dry_run else expected_hash
        self.snapshots: dict[Path, tuple[Path, str | None]] = {}
        self.writes: dict[Path, str] = {}
        self.private_json_paths: set[Path] = set()
        self.managed_ids: list[tuple[str, list[str], Path]] = []

    def read(self, path: Path) -> str | None:
        if path not in self.snapshots:
            canonical_path = path.resolve()
            try:
                raw = _config_bytes(canonical_path)
                self.snapshots[path] = (canonical_path, raw.decode("utf-8") if raw is not None else None)
            except UnicodeDecodeError as exc:
                if self.expected_hash is not None:
                    raise ConfigurationPreviewChanged() from exc
                raise
        return self.snapshots[path][1]

    def read_json(self, path: Path) -> dict[str, Any]:
        before = self.read(path)
        if before is None:
            return {}
        try:
            data = json.loads(before)
            if not isinstance(data, dict):
                raise ValueError(f"Expected a JSON object in {path}")
            return data
        except ValueError as exc:
            if self.expected_hash is not None:
                raise ConfigurationPreviewChanged() from exc
            raise

    def write(self, path: Path, content: str, *, private_json: bool = False) -> None:
        self.read(path)
        self.writes[path] = content
        if private_json:
            self.private_json_paths.add(path)

    def finish(self, result: dict[str, Any]) -> dict[str, Any]:
        # Use the same snapshots for generating, previewing and validating the writes.
        entries = [
            (str(self.snapshots[path][0]), self.snapshots[path][1], content)
            for path, content in self.writes.items()
        ]
        entries.sort(key=lambda entry: entry[0])
        preview_hash = hashlib.sha256(json.dumps(entries, separators=(",", ":")).encode("utf-8")).hexdigest()

        lock_file = None
        try:
            if not self.dry_run:
                state_key = hashlib.sha256(str(_sync_state_path().resolve()).encode("utf-8")).hexdigest()[:12]
                lock_path = Path(tempfile.gettempdir()) / f"alloy-config-{state_key}.lock"
                lock_file = lock_path.open("a+")
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
            if self.expected_hash is not None:
                if preview_hash != self.expected_hash:
                    raise ConfigurationPreviewChanged()
                for path in self.writes:
                    canonical_path, before = self.snapshots[path]
                    expected_bytes = before.encode("utf-8") if before is not None else None
                    if path.resolve() != canonical_path or _config_bytes(canonical_path) != expected_bytes:
                        raise ConfigurationPreviewChanged()
            writes = [
                _atomic_write_with_backup(
                    path, self.snapshots[path][1], content,
                    dry_run=self.dry_run, private_json=path in self.private_json_paths,
                )
                for path, content in self.writes.items()
            ]
            if not self.dry_run:
                for client, models, path in self.managed_ids:
                    _record_managed_ids(client, models, target_path=path)
            return {**result, "dry_run": self.dry_run, "preview_hash": preview_hash, "writes": writes}
        finally:
            if lock_file is not None:
                try:
                    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
                finally:
                    lock_file.close()


NON_CHAT_MODEL_TYPES = {
    "embedding",
    "embeddings",
    "rerank",
    "reranker",
    "audio",
    "tts",
    "asr",
    "whisper",
    "speech",
}


def _sync_state_path(target_path: Path | None = None) -> Path:
    override = os.getenv("ALLOY_SYNC_STATE_PATH")
    if override:
        return Path(override).expanduser()
    base_env = os.getenv("OMLX_BASE_PATH")
    if base_env:
        return Path(base_env).expanduser() / "alloy-sync-state.json"
    if target_path is not None:
        try:
            target_path.resolve().relative_to(Path.home().resolve())
        except ValueError:
            return target_path.parent / ".alloy-sync-state.json"
    return Path("~/.omlx/alloy-sync-state.json").expanduser()


def _read_sync_state(target_path: Path | None = None) -> dict[str, Any]:
    path = _sync_state_path(target_path)
    if path.is_file():
        try:
            data = _read_json(path)
            if isinstance(data, dict):
                return data
        except (OSError, ValueError):
            pass
    return {"version": 1, "clients": {}}


def _record_managed_ids(client_key: str, managed_ids: list[str], *, target_path: Path | None = None) -> None:
    path = _sync_state_path(target_path)
    state = _read_sync_state(target_path)
    clients = state.setdefault("clients", {})
    clients[client_key] = {
        "managed_ids": sorted(dict.fromkeys(managed_ids)),
        "last_synced_at": int(time.time()),
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=".alloy-sync.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(state, handle, indent=2)
            handle.write("\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _manifest_index(manifest: dict[str, Any] | None) -> dict[str, dict[str, Any]]:
    if not manifest:
        return {}
    return {m["slug"]: m for m in manifest.get("models", []) if isinstance(m, dict) and m.get("slug")}


def _normalize_discovered_model(
    model_id: str,
    *,
    display_name: str | None = None,
    context_window: int | None = None,
    max_tokens: int | None = None,
    supports_images: bool = False,
    supports_reasoning: bool = False,
    reasoning_levels: list[str] | None = None,
    thinking_modes: list[str] | None = None,
    preserve_thinking: bool = False,
    loaded: bool = False,
    is_default: bool = False,
    config_model_type: str = "",
) -> dict[str, Any]:
    ctx = int(context_window or 262_144)
    if ctx <= 0:
        ctx = 262_144
    out_max = int(max_tokens) if max_tokens and int(max_tokens) > 0 else (65_536 if ctx >= 131_072 else max(4096, ctx // 4))
    out_max = min(out_max, ctx)
    levels = [lvl for lvl in (reasoning_levels or []) if isinstance(lvl, str) and lvl]
    modes = [m for m in (thinking_modes or []) if isinstance(m, str) and m]
    return {
        "id": model_id,
        "display_name": display_name or model_id,
        "context_window": ctx,
        "max_tokens": out_max,
        "supports_images": bool(supports_images),
        "supports_reasoning": bool(supports_reasoning or levels or modes),
        "reasoning_levels": levels,
        "thinking_modes": modes,
        "preserve_thinking": bool(preserve_thinking),
        "loaded": bool(loaded),
        "is_default": bool(is_default),
        "config_model_type": config_model_type,
    }


def _model_entry_fallback(
    slug: str,
    manifest: dict[str, Any] | None = None,
    *,
    context_window: int | None = None,
) -> dict[str, Any]:
    """Construct truthful defaults when an explicitly requested slug isn't discovered yet."""
    m_idx = _manifest_index(manifest)
    m_entry = m_idx.get(slug, {})
    low = slug.lower()
    is_qwen4 = "qwen4" in low
    is_inkling = "inkling" in low
    is_qwen35 = "qwen3.5" in low or "qwen3_5" in low
    is_known_reasoning = is_qwen4 or is_inkling or is_qwen35 or any(
        tag in low for tag in ("deepseek-r1", "qwq", "thinking", "reasoner", "gpt-oss", "r1-")
    )
    is_vlm = is_qwen4 or is_inkling or is_qwen35 or ("-vl" in low) or ("vlm" in low) or ("vision" in low)
    ctx = context_window or m_entry.get("context_window") or (1_048_576 if (is_qwen4 or is_inkling) else 262_144)
    levels = ["off", "low", "medium", "high", "xhigh"] if is_qwen4 else (
        ["low", "medium", "high", "xhigh", "max"] if is_inkling else (
            ["low", "medium", "high"] if is_known_reasoning else []
        )
    )
    return _normalize_discovered_model(
        slug,
        context_window=ctx,
        supports_images=is_vlm,
        supports_reasoning=is_known_reasoning,
        reasoning_levels=levels,
        thinking_modes=["auto", "on_unlimit", "on_limit", "off"] if is_known_reasoning else [],
        preserve_thinking=is_qwen4,
    )


def _discover_models_from_disk(models_dir: Path, manifest: dict[str, Any] | None = None) -> list[dict[str, Any]]:
    """Offline fallback: scan ~/.omlx/models/*/config.json and ~/.omlx/model_settings.json."""
    if not models_dir.is_dir():
        return []

    settings_file = Path(os.getenv("OMLX_BASE_PATH", "~/.omlx")).expanduser() / "model_settings.json"
    saved_settings: dict[str, dict[str, Any]] = {}
    if settings_file.is_file():
        try:
            raw = _read_json(settings_file)
            if isinstance(raw.get("models"), dict):
                saved_settings = raw["models"]
        except (OSError, ValueError):
            pass

    m_idx = _manifest_index(manifest)
    discovered_dirs: list[tuple[str, Path]] = []
    for child in sorted(models_dir.iterdir()):
        if child.name.startswith(".") or not child.is_dir():
            continue
        if (child / "config.json").is_file():
            discovered_dirs.append((child.name, child))
        else:
            # Support nested org/model directories created by HF downloads
            for nested in sorted(child.iterdir()):
                if nested.name.startswith(".") or not nested.is_dir():
                    continue
                if (nested / "config.json").is_file():
                    discovered_dirs.append((f"{child.name}/{nested.name}", nested))

    out: list[dict[str, Any]] = []
    for slug, model_dir in discovered_dirs:
        try:
            cfg = _read_json(model_dir / "config.json")
        except (OSError, ValueError):
            cfg = {}
        model_type = str(cfg.get("model_type") or "").lower()
        if any(bad in model_type for bad in NON_CHAT_MODEL_TYPES):
            continue

        tok_cfg_path = model_dir / "tokenizer_config.json"
        tok_cfg: dict[str, Any] = {}
        if tok_cfg_path.is_file():
            try:
                tok_cfg = _read_json(tok_cfg_path)
            except (OSError, ValueError):
                pass
        chat_tpl = str(tok_cfg.get("chat_template") or "")
        jinja_file = model_dir / "chat_template.jinja"
        if not chat_tpl and jinja_file.is_file():
            try:
                chat_tpl = jinja_file.read_text(encoding="utf-8", errors="replace")[:8000]
            except OSError:
                pass

        ms = saved_settings.get(slug, {}) if isinstance(saved_settings.get(slug), dict) else {}
        text_cfg = cfg.get("text_config") if isinstance(cfg.get("text_config"), dict) else {}
        cfg_ctx = (
            ms.get("max_context_window")
            or cfg.get("max_position_embeddings")
            or text_cfg.get("max_position_embeddings")
            or cfg.get("max_sequence_length")
            or cfg.get("n_positions")
            or m_idx.get(slug, {}).get("context_window")
            or 262_144
        )
        low = slug.lower()
        supports_images = bool(
            cfg.get("vision_config")
            or "vl" in model_type
            or "qwen4" in model_type
            or "inkling" in model_type
            or "qwen4" in low
            or "inkling" in low
        )
        has_think_tpl = any(k in chat_tpl for k in ("enable_thinking", "reasoning_effort", "<think>"))
        supports_reasoning = bool(
            has_think_tpl
            or "qwen4" in low
            or "inkling" in low
            or "qwen3.5" in low
            or "qwen3_5" in low
            or "qwen3" in model_type
            or "deepseek" in low and "r1" in low
            or "qwq" in low
        )
        is_qwen4 = "qwen4" in low or "qwen4" in model_type
        is_inkling = "inkling" in low or "inkling" in model_type
        levels = ["off", "low", "medium", "high", "xhigh"] if is_qwen4 else (
            ["low", "medium", "high", "xhigh", "max"] if is_inkling else (
                ["low", "medium", "high"] if "reasoning_effort" in chat_tpl else []
            )
        )
        preserve_thinking = bool(ms.get("preserve_thinking") or is_qwen4 or "preserve_thinking" in chat_tpl)
        out.append(_normalize_discovered_model(
            slug,
            context_window=int(cfg_ctx),
            max_tokens=ms.get("max_tokens"),
            supports_images=supports_images,
            supports_reasoning=supports_reasoning,
            reasoning_levels=levels,
            thinking_modes=["auto", "on_unlimit", "on_limit", "off"] if supports_reasoning else [],
            preserve_thinking=preserve_thinking,
            is_default=bool(ms.get("is_default", False)),
            config_model_type=model_type,
        ))
    return out


def discover_local_models(
    base_url: str = "http://127.0.0.1:8000",
    *,
    models_dir: Path | None = None,
    manifest: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Discover real local models from live oMLX `/admin/api/models` with offline disk fallback."""
    root_url, _, _ = _normalize_urls(base_url)
    m_idx = _manifest_index(manifest)

    # 1. Live oMLX API
    headers = {"Accept": "application/json"}
    api_key = resolve_local_api_key(root_url)
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    try:
        req = Request(f"{root_url}/admin/api/models", headers=headers, method="GET")
        with urlopen(req, timeout=1.5) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        raw_models = payload.get("models", []) if isinstance(payload, dict) else []
        live_out: list[dict[str, Any]] = []
        for m in raw_models:
            if not isinstance(m, dict) or not m.get("id"):
                continue
            if m.get("is_hidden") or m.get("is_helper") or m.get("virtual") or str(m.get("model_path") or "").startswith("builtin://"):
                continue
            mtype = str(m.get("model_type") or m.get("engine_type") or "").lower()
            if mtype in NON_CHAT_MODEL_TYPES:
                continue
            slug = str(m["id"])
            settings = m.get("settings") if isinstance(m.get("settings"), dict) else {}
            ctx = (
                settings.get("max_context_window")
                or m.get("model_context_length")
                or m_idx.get(slug, {}).get("context_window")
                or 262_144
            )
            thinking_modes = list(m.get("thinking_modes") or [])
            reasoning_levels = list(m.get("reasoning_levels") or m.get("reasoning_effort_options") or m.get("reasoning_efforts") or [])
            supports_reasoning = bool(
                thinking_modes
                or reasoning_levels
                or m.get("thinking_default") is not None
                or m.get("thinking_forced")
            )
            supports_images = (mtype == "vlm") or (str(m.get("engine_type") or "").lower() == "vlm")
            preserve_thinking = bool(
                settings.get("preserve_thinking")
                if settings.get("preserve_thinking") is not None
                else (m.get("preserve_thinking_default") or ("qwen4" in slug.lower()))
            )
            live_out.append(_normalize_discovered_model(
                slug,
                display_name=m.get("display_name") or slug,
                context_window=int(ctx),
                max_tokens=settings.get("max_tokens"),
                supports_images=supports_images,
                supports_reasoning=supports_reasoning,
                reasoning_levels=reasoning_levels,
                thinking_modes=thinking_modes,
                preserve_thinking=preserve_thinking,
                loaded=bool(m.get("loaded", False)),
                is_default=bool(m.get("is_default", False)),
                config_model_type=str(m.get("config_model_type") or ""),
            ))
        return {"source": "live", "models": live_out}
    except (OSError, URLError, ValueError, TimeoutError):
        pass

    # 2. Offline disk scan fallback
    scan_dir = models_dir if models_dir is not None else _models_dir()
    disk_models = _discover_models_from_disk(scan_dir, manifest=manifest)
    return {"source": "disk", "models": disk_models}


def _pi_model_entry(info: dict[str, Any]) -> dict[str, Any]:
    slug = info["id"]
    ctx = int(info["context_window"])
    max_toks = int(info["max_tokens"])
    inputs = ["text", "image"] if info["supports_images"] else ["text"]
    ctx_label = f"{ctx // 1024}K" if ctx < 1_048_576 else f"{ctx // 1_048_576}M"
    entry: dict[str, Any] = {
        "id": slug,
        "name": f"{slug} ({ctx_label})",
        "reasoning": bool(info["supports_reasoning"]),
        "input": inputs,
        "contextWindow": ctx,
        "maxTokens": max_toks,
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
    }
    if info["supports_reasoning"]:
        levels_set = {lvl.lower() for lvl in info.get("reasoning_levels", [])}
        if "qwen4" in slug.lower():
            thinking_map: dict[str, str | None] = {
                "off": "off",
                "minimal": None,
                "low": "low",
                "medium": "medium",
                "high": "high",
                "xhigh": "xhigh",
                "max": None,
            }
        else:
            thinking_map = {
                "off": "off",
                "minimal": "minimal" if "minimal" in levels_set else None,
                "low": "low" if ("low" in levels_set or not levels_set) else None,
                "medium": "medium" if ("medium" in levels_set or not levels_set) else None,
                "high": "high" if ("high" in levels_set or not levels_set) else None,
                "xhigh": "xhigh" if "xhigh" in levels_set else None,
                "max": "max" if "max" in levels_set else None,
            }
        kwargs_block: dict[str, Any] = {
            "enable_thinking": {"$var": "thinking.enabled"},
        }
        if levels_set or "qwen4" in slug.lower():
            kwargs_block["reasoning_effort"] = {"$var": "thinking.effort", "omitWhenOff": True}
        if info.get("preserve_thinking"):
            kwargs_block["preserve_thinking"] = True
        entry["thinkingLevelMap"] = thinking_map
        entry["compat"] = {
            "supportsReasoningEffort": bool(levels_set or "qwen4" in slug.lower()),
            "thinkingFormat": "chat-template",
            "chatTemplateKwargs": kwargs_block,
        }
    return entry


def _opencode_model_entry(info: dict[str, Any]) -> dict[str, Any]:
    supports_images = bool(info["supports_images"])
    entry: dict[str, Any] = {
        "name": info["id"],
        "modalities": {
            "input": ["text", "image"] if supports_images else ["text"],
            "output": ["text"],
        },
        "limit": {
            "context": int(info["context_window"]),
            "output": int(info["max_tokens"]),
        },
    }
    if supports_images:
        entry["attachment"] = True
    return entry


def _codex_model_entry(info: dict[str, Any], thinking: str) -> dict[str, Any]:
    slug = info["id"]
    ctx = int(info["context_window"])
    ctx_label = f"{ctx // 1024}K" if ctx < 1_048_576 else f"{ctx // 1_048_576}M"
    supported_levels = [lvl for lvl in info.get("reasoning_levels", []) if lvl in ("low", "medium", "high", "xhigh")]
    if info["supports_reasoning"] and not supported_levels:
        supported_levels = ["low", "medium", "high", "xhigh"]
    default_level = thinking if thinking in supported_levels else (supported_levels[-1] if supported_levels else "medium")
    return {
        "slug": slug,
        "display_name": slug,
        "description": f"Local MLX model served by oMLX ({ctx_label} context).",
        "default_reasoning_level": default_level,
        "supported_reasoning_levels": [
            {"effort": lvl, "description": f"{lvl.title()} reasoning effort"}
            for lvl in supported_levels
        ],
        "context_window": ctx,
        "shell_type": "shell_command",
        "visibility": "list",
        "supported_in_api": True,
        "input_modalities": ["text", "image"] if info["supports_images"] else ["text"],
        "supports_reasoning_summaries": False,
    }


def configure_t3(
    *,
    driver: str = "pi",
    enabled: bool = True,
    dry_run: bool = False,
    expected_hash: str | None = None,
    _plan: _ConfigurationPlan | None = None,
) -> dict[str, Any]:
    """Safely enable or disable a provider instance (default `pi`) in ~/.t3/userdata/settings.json."""
    t3_settings = Path(os.getenv("T3_SETTINGS_PATH", "~/.t3/userdata/settings.json")).expanduser()
    plan = _plan or _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)
    updated_t3 = plan.read_json(t3_settings)
    # Preserve existing fields (such as usageAccess, customModels) on providerInstances[driver]
    existing_inst = dict(updated_t3.get("providerInstances", {}).get(driver, {}))
    existing_inst["driver"] = driver
    existing_inst["enabled"] = bool(enabled)
    updated_t3.setdefault("providerInstances", {})[driver] = existing_inst
    plan.write(t3_settings, json.dumps(updated_t3, indent=2) + "\n")
    result = {
        "client": "t3",
        "driver": driver,
        "enabled": bool(enabled),
    }
    return result if _plan is not None else plan.finish(result)


def configure_pi(
    manifest: dict[str, Any],
    *,
    model: str | None = None,
    thinking: str = "high",
    base_url: str = "http://127.0.0.1:8000",
    configure_t3: bool = False,
    make_default: bool = False,
    dry_run: bool = False,
    discovered_models: list[dict[str, Any]] | None = None,
    initial_model: str | None = None,
    expected_hash: str | None = None,
    _plan: _ConfigurationPlan | None = None,
) -> dict[str, Any]:
    """Safely sync live local oMLX models into ~/.pi/agent/{models,settings}.json without clobbering user entries."""
    agent_dir = Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    _, openai_url, _ = _normalize_urls(base_url)
    plan = _plan or _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)

    models_path = agent_dir / "models.json"
    updated_models = plan.read_json(models_path)
    existing_omlx = updated_models.get("providers", {}).get("omlx", {})
    existing_list = [m for m in existing_omlx.get("models", []) if isinstance(m, dict) and "id" in m]

    if discovered_models is None:
        discovered_models = discover_local_models(base_url, manifest=manifest)["models"]
    target_infos: dict[str, dict[str, Any]] = {info["id"]: dict(info) for info in discovered_models}
    if model and model not in target_infos:
        target_infos[model] = _model_entry_fallback(model, manifest)

    sync_state = _read_sync_state(models_path)
    prev_managed = set(sync_state.get("clients", {}).get("pi", {}).get("managed_ids", []))
    legacy_manifest_ids = {m["slug"] for m in manifest.get("models", []) if isinstance(m, dict) and m.get("slug")}
    prune_pool = prev_managed | legacy_manifest_ids

    by_id: dict[str, dict[str, Any]] = {}
    # Keep custom (non-Alloy-managed) user entries intact; prune only removed Alloy-managed slugs
    for m in existing_list:
        mid = m["id"]
        if mid in target_infos or mid not in prune_pool:
            by_id[mid] = dict(m)
    # Upsert all discovered local models with truthful metadata
    for mid, info in target_infos.items():
        by_id[mid] = _pi_model_entry(info)

    resolved_key = resolve_local_api_key(base_url)
    omlx_provider = dict(existing_omlx)
    existing_key = omlx_provider.get("apiKey")
    if resolved_key:
        effective_key = resolved_key
    elif _is_managed_local_key(existing_key) and not _is_loopback_url(base_url):
        effective_key = _PLACEHOLDER_API_KEY
    else:
        effective_key = existing_key or _PLACEHOLDER_API_KEY
    omlx_provider.update({
        "baseUrl": openai_url,
        "api": "openai-completions",
        "apiKey": effective_key,
        "authHeader": True,
        "models": list(by_id.values()),
    })
    updated_models.setdefault("providers", {})["omlx"] = omlx_provider

    settings_path = agent_dir / "settings.json"
    existing_settings = plan.read_json(settings_path)
    updated_settings = json.loads(json.dumps(existing_settings))
    if existing_settings.get("defaultModel"):
        initial_model = None
    effective_model = model or initial_model or next(iter(target_infos), None)
    if effective_model and (make_default or not existing_settings.get("defaultModel")):
        updated_settings.update({
            "defaultProvider": "omlx",
            "defaultModel": effective_model,
            "defaultThinkingLevel": thinking,
        })
    elif model is not None and existing_settings.get("defaultProvider") == "omlx":
        updated_settings["defaultThinkingLevel"] = thinking

    plan.write(models_path, json.dumps(updated_models, indent=2) + "\n", private_json=True)
    plan.write(settings_path, json.dumps(updated_settings, indent=2) + "\n")

    if configure_t3:
        globals()["configure_t3"](driver="pi", enabled=True, _plan=plan)

    plan.managed_ids.append(("pi", list(target_infos), models_path))

    result = {
        "client": "pi",
        "agent_dir": str(agent_dir),
        "model": effective_model,
        "thinking": thinking,
        "configure_t3": configure_t3,
        "make_default": make_default,
        "managed_models": sorted(target_infos.keys()),
    }
    return result if _plan is not None else plan.finish(result)


def configure_opencode(
    manifest: dict[str, Any],
    *,
    model: str | None = None,
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    make_default: bool = False,
    dry_run: bool = False,
    discovered_models: list[dict[str, Any]] | None = None,
    expected_hash: str | None = None,
    _plan: _ConfigurationPlan | None = None,
) -> dict[str, Any]:
    """Safely sync provider.omlx in ~/.config/opencode/opencode.json without clobbering user entries or defaults."""
    config_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
    _, openai_url, _ = _normalize_urls(base_url)

    plan = _plan or _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)
    updated = plan.read_json(config_path)
    updated.setdefault("provider", {})

    if discovered_models is None:
        discovered_models = discover_local_models(base_url, manifest=manifest)["models"]
    target_infos: dict[str, dict[str, Any]] = {info["id"]: dict(info) for info in discovered_models}
    if model and model not in target_infos:
        target_infos[model] = _model_entry_fallback(model, manifest, context_window=context_window)
    elif model and context_window:
        target_infos[model] = {**target_infos[model], "context_window": int(context_window)}

    sync_state = _read_sync_state(config_path)
    prev_managed = set(sync_state.get("clients", {}).get("opencode", {}).get("managed_ids", []))
    legacy_manifest_ids = {m["slug"] for m in manifest.get("models", []) if isinstance(m, dict) and m.get("slug")}
    prune_pool = prev_managed | legacy_manifest_ids

    existing_omlx = updated["provider"].get("omlx", {})
    existing_models_map = existing_omlx.get("models", {}) if isinstance(existing_omlx.get("models"), dict) else {}
    models_map: dict[str, Any] = {}
    for mid, m_val in existing_models_map.items():
        if mid in target_infos or mid not in prune_pool:
            models_map[mid] = m_val
    for mid, info in target_infos.items():
        models_map[mid] = _opencode_model_entry(info)

    options = dict(existing_omlx.get("options")) if isinstance(existing_omlx.get("options"), dict) else {}
    options["baseURL"] = openai_url
    if resolved_key := resolve_local_api_key(base_url):
        options["apiKey"] = resolved_key
    elif _is_managed_local_key(options.get("apiKey")) and not _is_loopback_url(base_url):
        options.pop("apiKey", None)
    provider_block: dict[str, Any] = {
        "npm": "@ai-sdk/openai-compatible",
        "name": "oMLX",
        "options": options,
        "models": models_map,
    }
    updated["provider"]["omlx"] = provider_block

    if make_default and model:
        updated["model"] = f"omlx/{model}"

    plan.write(config_path, json.dumps(updated, indent=2) + "\n", private_json=True)
    plan.managed_ids.append(("opencode", list(target_infos), config_path))
    result = {
        "client": "opencode",
        "model": model,
        "make_default": make_default,
        "managed_models": sorted(target_infos.keys()),
    }
    return result if _plan is not None else plan.finish(result)


def configure_codex_profile(
    manifest: dict[str, Any],
    *,
    model: str | None = None,
    thinking: str = "high",
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
    discovered_models: list[dict[str, Any]] | None = None,
    initial_model: str | None = None,
    expected_hash: str | None = None,
    _plan: _ConfigurationPlan | None = None,
) -> dict[str, Any]:
    """Write self-contained ~/.codex/omlx.config.toml + live model catalog JSON without touching config.toml."""
    _, openai_url, _ = _normalize_urls(base_url)
    codex_home = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
    profile_path = codex_home / "omlx.config.toml"
    endpoint_hash = hashlib.sha256(openai_url.encode("utf-8")).hexdigest()[:12]
    catalog_path = codex_home / f"omlx-codex-models-{endpoint_hash}.json"
    plan = _plan or _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)

    # Preserve top-level model and reasoning effort when syncing the catalog.
    existing_defaults: dict[str, str] = {}
    extra_lines: list[str] = []
    if (before := plan.read(profile_path)) is not None:
        in_owned_table = False
        at_root = True
        profile_lines = iter(before.splitlines())
        for line in profile_lines:
            stripped = line.strip()
            if stripped.startswith("["):
                at_root = False
                in_owned_table = stripped == "[model_providers.omlx]"
                if not in_owned_table:
                    extra_lines.append(line)
                continue
            if in_owned_table:
                continue
            if at_root:
                setting = re.match(
                    r"""^(['"]?)(model|model_reasoning_effort|model_provider|model_catalog_json|model_context_window)\1\s*=\s*""",
                    stripped,
                )
                if setting:
                    key = setting.group(2)
                    if key in ("model", "model_reasoning_effort"):
                        assignment = stripped
                        multiline = stripped[setting.end():].startswith(('"""', "'''"))
                        while True:
                            try:
                                value = tomllib.loads(assignment)[key]
                            except tomllib.TOMLDecodeError:
                                continuation = next(profile_lines, None) if multiline else None
                                if continuation is None:
                                    break
                                assignment += "\n" + continuation
                            else:
                                if isinstance(value, str):
                                    existing_defaults[key] = value
                                break
                    continue
            if stripped:
                extra_lines.append(line)

    if discovered_models is None:
        discovered_models = discover_local_models(base_url, manifest=manifest)["models"]
    target_infos: dict[str, dict[str, Any]] = {info["id"]: dict(info) for info in discovered_models}
    existing_model = existing_defaults.get("model")
    existing_effort = existing_defaults.get("model_reasoning_effort")
    effective_model = model or existing_model or initial_model or next(iter(target_infos), "qwen4-35b-oq6e-mtp")
    effective_thinking = thinking if model is not None else (existing_effort or thinking)

    if effective_model and effective_model not in target_infos:
        target_infos[effective_model] = _model_entry_fallback(effective_model, manifest, context_window=context_window)
    elif effective_model and context_window:
        target_infos[effective_model] = {**target_infos[effective_model], "context_window": int(context_window)}

    catalog_models = [_codex_model_entry(info, effective_thinking) for info in target_infos.values()]
    catalog_text = json.dumps({"models": catalog_models}, indent=2) + "\n"

    owned_lines = [
        f'model = {json.dumps(effective_model)}',
        'model_provider = "omlx"',
        f'model_catalog_json = {json.dumps(str(catalog_path))}',
    ]
    if effective_thinking in ("low", "medium", "high", "xhigh"):
        owned_lines.append(f'model_reasoning_effort = {json.dumps(effective_thinking)}')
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

    plan.write(catalog_path, catalog_text)
    plan.write(profile_path, profile_text)
    plan.managed_ids.append(("codex-profile", list(target_infos), profile_path))
    result = {
        "client": "codex-profile",
        "model": effective_model,
        "profile_path": str(profile_path),
        "catalog_path": str(catalog_path),
        "launch_command": f"OMLX_API_KEY={_shell_api_key(base_url)} codex --profile omlx -m {shlex.quote(effective_model)}",
        "legacy_warning": legacy_warning,
        "managed_models": sorted(target_infos.keys()),
    }
    return result if _plan is not None else plan.finish(result)


def configure_client(
    manifest: dict[str, Any],
    *,
    client: str,
    model: str | None = None,
    thinking: str = "high",
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    make_default: bool = False,
    t3: bool = False,
    dry_run: bool = False,
    expected_hash: str | None = None,
) -> dict[str, Any]:
    options = dict(model=model, base_url=base_url, dry_run=dry_run, expected_hash=expected_hash)
    if client == "pi":
        return configure_pi(manifest, thinking=thinking, make_default=make_default, configure_t3=t3, **options)
    if client == "opencode":
        return configure_opencode(manifest, context_window=context_window, make_default=make_default, **options)
    if client == "codex-profile":
        return configure_codex_profile(manifest, thinking=thinking, context_window=context_window, **options)
    raise ValueError(f"Unknown configuration client: {client}")


def sync_clients(
    manifest: dict[str, Any],
    *,
    clients: list[str] | None = None,
    preferred_model: str | None = None,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
    expected_hash: str | None = None,
) -> dict[str, Any]:
    """Sync local models for selected harnesses, or for configured harnesses by default."""
    discovery = discover_local_models(base_url, manifest=manifest)
    discovered = discovery["models"]
    live_ids = {m["id"] for m in discovered}
    initial_model = preferred_model if preferred_model in live_ids else None

    agent_dir = Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    pi_settings_path = agent_dir / "settings.json"
    oc_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()

    if clients is None:
        targets: list[str] = []
        for target, path, provider_key in (
            ("pi", agent_dir / "models.json", "providers"),
            ("opencode", oc_path, "provider"),
        ):
            try:
                if _read_json(path).get(provider_key, {}).get("omlx"):
                    targets.append(target)
            except (OSError, ValueError):
                pass
        codex_profile_path = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser() / "omlx.config.toml"
        if codex_profile_path.is_file():
            targets.append("codex-profile")
    else:
        targets = [("codex-profile" if c == "codex" else c) for c in clients]

    plan = _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)
    synced: list[str] = []
    skipped: list[str] = []
    warnings: list[str] = []

    for target in dict.fromkeys(targets):
        if target == "pi":
            configure_pi(
                manifest,
                model=None,
                base_url=base_url,
                configure_t3=False,
                make_default=False,
                discovered_models=discovered,
                initial_model=initial_model,
                _plan=plan,
            )
            synced.append("pi")
            if pi_settings_path.is_file():
                try:
                    ps = plan.read_json(pi_settings_path)
                    if ps.get("defaultProvider") == "omlx" and ps.get("defaultModel") and ps["defaultModel"] not in live_ids:
                        warnings.append(f"Pi default model omlx/{ps['defaultModel']} is no longer on disk.")
                except (OSError, ValueError):
                    pass
        elif target == "opencode":
            configure_opencode(
                manifest,
                model=None,
                base_url=base_url,
                make_default=False,
                discovered_models=discovered,
                _plan=plan,
            )
            synced.append("opencode")
            if oc_path.is_file():
                try:
                    oc = plan.read_json(oc_path)
                    default_m = str(oc.get("model") or "")
                    if default_m.startswith("omlx/") and default_m.removeprefix("omlx/") not in live_ids:
                        warnings.append(f"OpenCode default model {default_m} is no longer on disk.")
                except (OSError, ValueError):
                    pass
        elif target == "codex-profile":
            configure_codex_profile(
                manifest,
                model=None,
                base_url=base_url,
                discovered_models=discovered,
                initial_model=initial_model,
                _plan=plan,
            )
            synced.append("codex-profile")
        elif target == "t3":
            configure_t3(driver="pi", enabled=True, _plan=plan)
            synced.append("t3")
        else:
            skipped.append(target)

    return plan.finish({
        "client": "sync",
        "source": discovery["source"],
        "discovered_models": [m["id"] for m in discovered],
        "synced_clients": synced,
        "skipped_clients": skipped,
        "warnings": warnings,
    })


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


def _compute_catalog_drift(
    *,
    configured_ctx: dict[str, int | None],
    discovered_by_id: dict[str, dict[str, Any]],
    managed_pool: set[str],
    default_omlx_slug: str | None = None,
    configured_api_key: str | None = None,
    expected_api_key: str | None = None,
    is_loopback: bool = True,
) -> dict[str, Any]:
    added = sorted(mid for mid in discovered_by_id if mid not in configured_ctx)
    removed = sorted(mid for mid in configured_ctx if mid not in discovered_by_id and mid in managed_pool)
    updated = sorted(
        mid for mid in discovered_by_id
        if mid in configured_ctx
        and configured_ctx[mid] is not None
        and int(configured_ctx[mid] or 0) != int(discovered_by_id[mid]["context_window"])
    )
    deleted_default = (
        default_omlx_slug
        if (default_omlx_slug and discovered_by_id and default_omlx_slug not in discovered_by_id)
        else None
    )
    auth_drift = bool(
        (expected_api_key and configured_api_key != expected_api_key)
        or (not is_loopback and not expected_api_key and _is_managed_local_key(configured_api_key))
    )
    return {
        "has_drift": bool(added or removed or updated or deleted_default or auth_drift),
        "auth_drift": auth_drift,
        "added": added,
        "removed": removed,
        "updated": updated,
        "deleted_default": deleted_default,
    }


def _collect_clients(
    manifest: dict[str, Any],
    *,
    default_model: str | None = None,
    base_url: str | None = None,
    only_clients: list[str] | None = None,
) -> dict[str, Any]:
    clients: dict[str, Any] = {}
    selected = set(only_clients) if only_clients is not None else {"codex", "t3", "pi", "opencode", "claude"}
    resolved_base = base_url or os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000")
    resolved_key = resolve_local_api_key(resolved_base)
    discovery = discover_local_models(resolved_base, manifest=manifest)
    discovered_models = discovery["models"]
    discovered_by_id = {m["id"]: m for m in discovered_models}
    discovered_ids = [m["id"] for m in discovered_models]
    legacy_manifest_ids = {m["slug"] for m in manifest.get("models", []) if isinstance(m, dict) and m.get("slug")}

    # 1. Codex CLI
    codex_bin = _find_binary("codex") if "codex" in selected else None
    codex_home = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
    codex_cfg_path = codex_home / "config.toml"
    codex_profile_path = codex_home / "omlx.config.toml"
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

    codex_profile_models: list[str] = []
    codex_ctx_map: dict[str, int | None] = {}
    codex_profile_default: str | None = None
    if codex_profile_path.is_file():
        raw_profile = codex_profile_path.read_text(encoding="utf-8", errors="replace")
        m_mod = re.search(r'(?m)^\s*model\s*=\s*"([^"]+)"', raw_profile)
        if m_mod:
            codex_profile_default = m_mod.group(1)
        m_cat = re.search(r'(?m)^\s*model_catalog_json\s*=\s*"([^"]+)"', raw_profile)
        if m_cat:
            cat_file = Path(m_cat.group(1)).expanduser()
            if cat_file.is_file():
                try:
                    cat_json = _read_json(cat_file)
                    for item in cat_json.get("models", []):
                        if isinstance(item, dict) and item.get("slug"):
                            codex_profile_models.append(item["slug"])
                            codex_ctx_map[item["slug"]] = item.get("context_window")
                except (OSError, ValueError):
                    pass

    codex_sync_state = _read_sync_state(codex_profile_path)
    codex_managed = set(codex_sync_state.get("clients", {}).get("codex-profile", {}).get("managed_ids", [])) | legacy_manifest_ids
    codex_catalog_drift = (
        _compute_catalog_drift(
            configured_ctx=codex_ctx_map,
            discovered_by_id=discovered_by_id,
            managed_pool=codex_managed,
            default_omlx_slug=codex_profile_default,
        )
        if codex_profile_path.is_file()
        else None
    )

    clients["codex"] = {
        "id": "codex",
        "display_name": "Codex CLI",
        "binary": codex_bin,
        "installed": codex_bin is not None,
        "version": _binary_version(codex_bin),
        "protocol": "/v1/responses",
        "install_hint": INSTALL_HINTS["codex"],
        "config_paths": [str(codex_profile_path), str(codex_cfg_path)],
        "configured": codex_profile_path.is_file() or codex_bin is not None,
        "profile_configured": codex_profile_path.is_file(),
        "launch_scoped": True,
        "omlx_models": codex_profile_models if codex_profile_models else discovered_ids,
        "current_default": codex_default,
        "drift": None,
        "catalog_drift": codex_catalog_drift,
        "mcp_registered": codex_mcp_registered,
        "mcp_config_path": str(codex_cfg_path),
        "mcp_supports_auto": True,
        "note": "Launch-scoped via `omlx launch codex` or `~/.codex/omlx.config.toml` — never modifies your cloud ~/.codex/config.toml default.",
    }

    # 2. Pi (coding agent harness) & 3. T3 Code (metaharness)
    pi_bin = _find_binary("pi") if "pi" in selected else None
    t3_bin = _find_binary("t3") if "t3" in selected else None
    t3_app = _detect_t3_app() if "t3" in selected else None
    agent_dir = Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    pi_models_path = agent_dir / "models.json"
    pi_settings_path = agent_dir / "settings.json"
    t3_settings_path = Path(os.getenv("T3_SETTINGS_PATH", "~/.t3/userdata/settings.json")).expanduser()

    pi_omlx_models: list[str] = []
    pi_ctx_map: dict[str, int | None] = {}
    pi_default: str | None = None
    pi_default_omlx_slug: str | None = None
    pi_thinking: str | None = None
    pi_api_key: str | None = None
    if pi_models_path.is_file():
        try:
            pi_m = _read_json(pi_models_path)
            pi_provider = pi_m.get("providers", {}).get("omlx", {})
            pi_api_key = pi_provider.get("apiKey")
            for m_item in pi_provider.get("models", []):
                if isinstance(m_item, dict) and m_item.get("id"):
                    pi_omlx_models.append(m_item["id"])
                    pi_ctx_map[m_item["id"]] = m_item.get("contextWindow")
        except (OSError, ValueError):
            pass
    if pi_settings_path.is_file():
        try:
            pi_s = _read_json(pi_settings_path)
            prov = pi_s.get("defaultProvider")
            mod = pi_s.get("defaultModel")
            pi_default = f"{prov}/{mod}" if prov and mod else mod
            if prov == "omlx" and mod:
                pi_default_omlx_slug = str(mod)
            pi_thinking = pi_s.get("defaultThinkingLevel")
        except (OSError, ValueError):
            pass

    t3_pi_enabled = False
    t3_pi_models: list[str] = []
    t3_raw_instances: dict[str, Any] = {}
    if "t3" in selected and t3_settings_path.is_file():
        try:
            t3_cfg = _read_json(t3_settings_path)
            if isinstance(t3_cfg.get("providerInstances"), dict):
                t3_raw_instances = t3_cfg["providerInstances"]
            pi_inst = t3_raw_instances.get("pi", {}) if isinstance(t3_raw_instances.get("pi"), dict) else {}
            t3_pi_enabled = bool(pi_inst.get("enabled"))
            t3_pi_models = list(pi_inst.get("customModels") or [])
        except (OSError, ValueError):
            pass

    pi_drift = None
    if default_model and pi_default and pi_default != f"omlx/{default_model}":
        pi_drift = f"Configured for {pi_default}; server default is {default_model}."

    pi_sync_state = _read_sync_state(pi_models_path)
    pi_managed = set(pi_sync_state.get("clients", {}).get("pi", {}).get("managed_ids", [])) | legacy_manifest_ids
    pi_catalog_drift = (
        _compute_catalog_drift(
            configured_ctx=pi_ctx_map,
            discovered_by_id=discovered_by_id,
            managed_pool=pi_managed,
            default_omlx_slug=pi_default_omlx_slug,
            configured_api_key=pi_api_key,
            expected_api_key=resolved_key,
            is_loopback=_is_loopback_url(resolved_base),
        )
        if pi_omlx_models
        else None
    )

    # T3 Code inherits all models registered in ~/.pi/agent/models.json whenever providerInstances.pi.enabled is true.
    effective_t3_models = list(dict.fromkeys([
        *t3_pi_models,
        *([f"omlx/{m}" for m in pi_omlx_models] if t3_pi_enabled else []),
    ]))

    # Build compositional T3 Code providerInstances summary (T3 Code is a metaharness over multiple drivers)
    t3_instances: list[dict[str, Any]] = []
    seen_inst_keys: set[str] = set()
    # Always surface Pi bridge first since it's the primary local oMLX catalog bridge
    pi_raw = t3_raw_instances.get("pi") if isinstance(t3_raw_instances.get("pi"), dict) else {}
    t3_instances.append({
        "id": "pi",
        "driver": str(pi_raw.get("driver") or "pi"),
        "display_name": "Pi (Local oMLX Bridge)",
        "enabled": bool(pi_raw.get("enabled", False)),
        "local_bridge": True,
        "model_count": len(effective_t3_models),
        "detail": (
            f"Bridges {len(pi_omlx_models)} local oMLX model(s) from ~/.pi/agent/models.json"
            if t3_pi_enabled and pi_omlx_models
            else ("Enabled — configure Pi to populate local oMLX models" if t3_pi_enabled else "Disabled in ~/.t3/userdata/settings.json")
        ),
    })
    seen_inst_keys.add("pi")

    driver_labels = {
        "codex": "Codex CLI",
        "claudeAgent": "Claude Code",
        "opencode": "OpenCode",
        "antigravity": "Antigravity",
    }
    for inst_key, inst_val in sorted(t3_raw_instances.items()):
        if inst_key in seen_inst_keys or not isinstance(inst_val, dict):
            continue
        driver = str(inst_val.get("driver") or inst_key)
        # In T3 Code settings, omitting `enabled` (as Codex does) means active unless explicitly `false`.
        is_enabled = inst_val.get("enabled") is not False
        detail = (
            "Cloud-managed in ~/.codex/config.toml (use omlx launch codex for local CLI sessions)"
            if driver == "codex"
            else (
                "Cloud-managed in Claude Code (use omlx launch claude for local CLI sessions)"
                if driver == "claudeAgent"
                else "Managed inside T3 Code"
            )
        )
        t3_instances.append({
            "id": inst_key,
            "driver": driver,
            "display_name": driver_labels.get(driver, driver),
            "enabled": is_enabled,
            "local_bridge": False,
            "model_count": len(inst_val.get("customModels") or []),
            "detail": detail,
        })

    clients["t3"] = {
        "id": "t3",
        "display_name": "T3 Code",
        "binary": t3_bin,
        "installed": bool(t3_app or t3_bin),
        "version": _binary_version(t3_bin) if "t3" in selected else None,
        "protocol": "metaharness",
        "install_hint": INSTALL_HINTS["t3"],
        "t3_install_hint": INSTALL_HINTS["t3"],
        "t3_app": t3_app,
        "t3_binary": t3_bin,
        "t3_installed": bool(t3_app or t3_bin),
        "t3_pi_enabled": t3_pi_enabled,
        "t3_pi_models": effective_t3_models,
        "provider_instances": t3_instances,
        "config_paths": [str(t3_settings_path), str(pi_models_path)],
        "configured": bool(t3_pi_enabled and pi_omlx_models),
        "omlx_models": pi_omlx_models if t3_pi_enabled else [],
        "current_default": None,
        "current_thinking": None,
        "drift": None,
        "catalog_drift": pi_catalog_drift if t3_pi_enabled else None,
        "mcp_registered": False,
        "mcp_config_path": None,
        "mcp_supports_auto": False,
        "note": "T3 Code orchestrates multiple agent drivers (Pi, Codex, Claude Code). Alloy bridges local MLX models through T3's Pi provider without altering your cloud Codex or Claude accounts.",
    }

    clients["pi"] = {
        "id": "pi",
        "display_name": "Pi",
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
        "config_paths": [str(pi_models_path), str(pi_settings_path)],
        "configured": bool(pi_omlx_models),
        "omlx_models": pi_omlx_models,
        "current_default": pi_default,
        "current_thinking": pi_thinking,
        "drift": pi_drift,
        "catalog_drift": pi_catalog_drift,
        "mcp_registered": False,
        "mcp_config_path": None,
        "mcp_supports_auto": False,
        "install_steps": [
            "1. Install the Pi coding agent harness: `npm install -g @earendil-works/pi-coding-agent`",
            "2. Run `alloy pi` (or `alloy sync --clients pi`) to sync local oMLX models into `~/.pi/agent/models.json`.",
            "3. Optionally pass `--configure-t3` (or `alloy sync --clients pi t3`) so T3 Code picks up your local models automatically.",
        ],
    }

    # 4. OpenCode
    oc_bin = _find_binary("opencode") if "opencode" in selected else None
    oc_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
    oc_omlx_models: list[str] = []
    oc_ctx_map: dict[str, int | None] = {}
    oc_default: str | None = None
    oc_default_omlx_slug: str | None = None
    oc_mcp_registered = False
    oc_api_key: str | None = None
    if oc_path.is_file():
        try:
            oc_cfg = _read_json(oc_path)
            oc_default = oc_cfg.get("model")
            if isinstance(oc_default, str) and oc_default.startswith("omlx/"):
                oc_default_omlx_slug = oc_default.removeprefix("omlx/")
            oc_provider = oc_cfg.get("provider", {}).get("omlx", {})
            oc_options = oc_provider.get("options")
            if isinstance(oc_options, dict):
                oc_api_key = oc_options.get("apiKey")
            oc_models_dict = oc_provider.get("models", {})
            if isinstance(oc_models_dict, dict):
                for mid, mobj in oc_models_dict.items():
                    oc_omlx_models.append(mid)
                    oc_ctx_map[mid] = (mobj.get("limit") or {}).get("context") if isinstance(mobj, dict) else None
            oc_mcp_registered = isinstance(oc_cfg.get("mcp", {}).get("alloy"), dict)
        except (OSError, ValueError):
            pass

    oc_sync_state = _read_sync_state(oc_path)
    oc_managed = set(oc_sync_state.get("clients", {}).get("opencode", {}).get("managed_ids", [])) | legacy_manifest_ids
    oc_catalog_drift = (
        _compute_catalog_drift(
            configured_ctx=oc_ctx_map,
            discovered_by_id=discovered_by_id,
            managed_pool=oc_managed,
            default_omlx_slug=oc_default_omlx_slug,
            configured_api_key=oc_api_key,
            expected_api_key=resolved_key,
            is_loopback=_is_loopback_url(resolved_base),
        )
        if oc_omlx_models
        else None
    )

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
        "catalog_drift": oc_catalog_drift,
        "mcp_registered": oc_mcp_registered,
        "mcp_config_path": str(oc_path),
        "mcp_supports_auto": True,
        "note": "Adds/updates provider.omlx cleanly; preserves custom entries and your existing default model unless 'Make default' is checked.",
    }

    # 5. Claude Code
    claude_bin = _find_binary("claude") if "claude" in selected else None
    claude_json_path = Path(os.getenv("CLAUDE_CONFIG_PATH", "~/.claude.json")).expanduser()
    claude_mcp_registered = False
    if claude_json_path.is_file():
        try:
            c_cfg = _read_json(claude_json_path)
            claude_mcp_registered = isinstance(c_cfg.get("mcpServers", {}).get("alloy"), dict)
        except (OSError, ValueError):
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
        "omlx_models": discovered_ids,
        "current_default": None,
        "drift": None,
        "catalog_drift": None,
        "mcp_registered": claude_mcp_registered,
        "mcp_config_path": str(claude_json_path),
        "mcp_supports_auto": True,
        "note": "Uses Anthropic /v1/messages via `omlx launch claude` (disables LSP tool to preserve KV prefix cache; sets auto-compact window for 100K-1M).",
    }

    clients = {cid: status for cid, status in clients.items() if cid in selected}
    for client_id, status in clients.items():
        status["clean_version"] = _parse_semver(status["version"])
        status["update_command"] = _update_command(client_id, status["binary"])

    return {
        "clients": clients,
        "discovered_models": discovered_ids,
        "discovery_source": discovery["source"],
    }


def _shell_api_key(base_url: str) -> str:
    # Resolve at launch so the copyable command stays valid after a rotation and contains no credentials.
    code = (
        "import sys; sys.path.insert(0, sys.argv[1]); "
        "from alloy.cli import resolve_local_api_key; print(resolve_local_api_key(sys.argv[2]) or 'omlx')"
    )
    command = shlex.join([sys.executable, "-c", code, str(ROOT), base_url])
    return f'"$({command})"'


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
            "ANTHROPIC_AUTH_TOKEN": resolve_local_api_key(root_url) or "omlx",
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
        env_prefix = " ".join(
            f"{k}={_shell_api_key(root_url)}" if k == "ANTHROPIC_AUTH_TOKEN" else f"{k}={shlex.quote(v)}"
            for k, v in env.items()
        )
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
        os.execvpe(str(omlx_python), [str(omlx_python), "-m", "alloy.studio", "template-worker"], env)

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
    expected_hash: str | None = None,
) -> dict[str, Any]:
    """Safely upsert ONLY the `alloy` MCP server entry in OpenCode, Claude Code, or Codex CLI."""
    root_url, _, _ = _normalize_urls(base_url)
    repo_str = str(ROOT)
    plan = _ConfigurationPlan(dry_run=dry_run, expected_hash=expected_hash)

    if client == "opencode":
        config_path = Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()
        updated = plan.read_json(config_path)
        updated.setdefault("mcp", {})
        # OpenCode documented local MCP schema: type="local", command=[...], environment={...}
        updated["mcp"]["alloy"] = {
            "type": "local",
            "command": ["uv", "run", "--directory", repo_str, "alloy", "mcp"],
            "environment": {"OMLX_BASE_URL": root_url},
            "enabled": True,
        }
        plan.write(config_path, json.dumps(updated, indent=2) + "\n", private_json=True)
        return plan.finish({"client": "opencode-mcp"})

    if client == "claude":
        config_path = Path(os.getenv("CLAUDE_CONFIG_PATH", "~/.claude.json")).expanduser()
        updated = plan.read_json(config_path)
        updated.setdefault("mcpServers", {})
        updated["mcpServers"]["alloy"] = {
            "type": "stdio",
            "command": "uv",
            "args": ["run", "--directory", repo_str, "alloy", "mcp"],
            "env": {"OMLX_BASE_URL": root_url},
        }
        plan.write(config_path, json.dumps(updated, indent=2) + "\n")
        return plan.finish({"client": "claude-mcp"})

    if client == "codex":
        import tomllib

        codex_home = Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
        config_path = codex_home / "config.toml"
        before = plan.read(config_path) or ""
        if before.strip():
            # Verify input TOML parses cleanly before touching it
            try:
                tomllib.loads(before)
            except tomllib.TOMLDecodeError as exc:
                if plan.expected_hash is not None:
                    raise ConfigurationPreviewChanged() from exc
                raise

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
        plan.write(config_path, after)
        return plan.finish({"client": "codex-mcp"})

    raise ValueError(f"Auto MCP registration is not supported for client: {client}")


EXPECTED_MCP_TOOLS = {
    "alloy_status",
    "alloy_list_models",
    "alloy_load_model",
    "alloy_unload_model",
    "alloy_set_default_model",
    "alloy_apply_suggested_specs",
    "alloy_get_model_settings",
    "alloy_update_model_settings",
    "alloy_speed_check",
    "alloy_sync_clients",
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
        [sys.executable, "-m", "alloy.mcp_server"],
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
    """Register `alloy studio ...` subcommands."""
    studio = subparsers.add_parser("studio", help="JSON harness sync, MCP verification, and update-check commands")
    sc = studio.add_subparsers(dest="studio_command", required=True)

    info = sc.add_parser("info", help="Return manifest, profiles, drafts, and paths as JSON")
    info.add_argument("--probe-runtime", action="store_true")
    info.add_argument("--json", action="store_true", default=True)
    info.set_defaults(studio_run=lambda a: _emit(_envelope_ok(_collect_info(manifest, probe_runtime=a.probe_runtime))))

    clients = sc.add_parser("clients", help="Inspect T3 Code, Pi, Codex, OpenCode, and Claude Code status")
    clients.add_argument("--clients", nargs="*", choices=tuple(BINARY_CANDIDATES), default=None)
    clients.add_argument("--default-model", default=None)
    clients.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    clients.add_argument("--json", action="store_true", default=True)
    clients.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        _collect_clients(manifest, default_model=a.default_model, base_url=a.base_url, only_clients=a.clients)
    )))

    updates = sc.add_parser("check-updates", help="Check installed CLI versions against npm")
    updates.add_argument("--clients", nargs="*", choices=tuple(BINARY_CANDIDATES), default=None)
    updates.add_argument("--timeout", type=float, default=3.0)
    updates.add_argument("--json", action="store_true", default=True)
    updates.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        check_client_updates(clients=a.clients, timeout=a.timeout)
    )))

    cfg = sc.add_parser("configure", help="Safely configure T3 Code, Pi, OpenCode, or Codex profile (supports --dry-run)")
    cfg.add_argument("client", choices=("t3", "pi", "opencode", "codex-profile"))
    cfg.add_argument("--model", default=None)
    cfg.add_argument("--driver", default="pi")
    cfg.add_argument("--disable", action="store_true")
    cfg.add_argument("--thinking", default="high")
    cfg.add_argument("--context", type=int, default=None)
    cfg.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cfg.add_argument("--make-default", action="store_true")
    cfg.add_argument("--t3", action="store_true")
    cfg.add_argument("--dry-run", action="store_true")
    cfg.add_argument("--expected-hash")
    cfg.add_argument("--json", action="store_true", default=True)

    def _run_cfg(a: argparse.Namespace) -> None:
        if a.client == "t3":
            res = configure_t3(driver=a.driver, enabled=not a.disable, dry_run=a.dry_run, expected_hash=a.expected_hash)
        else:
            res = configure_client(
                manifest,
                client=a.client,
                model=ALIASES.get(a.model, a.model) if a.model else None,
                thinking=a.thinking,
                context_window=a.context,
                base_url=a.base_url,
                make_default=a.make_default,
                t3=a.t3,
                dry_run=a.dry_run,
                expected_hash=a.expected_hash,
            )
        _emit(_envelope_ok(res))

    cfg.set_defaults(studio_run=_run_cfg)

    sync = sc.add_parser("sync", help="Sync local models for selected or already-configured harnesses")
    sync.add_argument("--clients", nargs="*", default=None)
    sync.add_argument("--model", default=None)
    sync.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    sync.add_argument("--dry-run", action="store_true")
    sync.add_argument("--expected-hash")
    sync.add_argument("--json", action="store_true", default=True)
    sync.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        sync_clients(
            manifest,
            clients=a.clients,
            preferred_model=ALIASES.get(a.model, a.model) if a.model else None,
            base_url=a.base_url,
            dry_run=a.dry_run,
            expected_hash=a.expected_hash,
        )
    )))

    mcp_cfg = sc.add_parser("configure-mcp", help="Safely register Alloy MCP in OpenCode, Claude Code, or Codex CLI")
    mcp_cfg.add_argument("client", choices=("opencode", "claude", "codex"))
    mcp_cfg.add_argument("--base-url", default=os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    mcp_cfg.add_argument("--dry-run", action="store_true")
    mcp_cfg.add_argument("--expected-hash")
    mcp_cfg.add_argument("--json", action="store_true", default=True)
    mcp_cfg.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        configure_mcp(client=a.client, base_url=a.base_url, dry_run=a.dry_run, expected_hash=a.expected_hash)
    )))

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
    parser = argparse.ArgumentParser(prog="alloy-bridge")
    sub = parser.add_subparsers(dest="top", required=True)
    add_studio_subparser(sub, manifest)
    args = parser.parse_args(["studio", *(argv if argv is not None else sys.argv[1:])])
    args.run(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
