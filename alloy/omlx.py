"""Shared oMLX runtime, oMLX.app interop, loopback auth, and local model discovery."""

from __future__ import annotations

from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
import fcntl
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
from typing import Any
from urllib.error import URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
STARTER = "qwen4-35b-oq6e-mtp"
ALIASES: dict[str, str] = {
    "qwen4-6bit": "qwen4-35b-oq6e-mtp",
    "qwen4-5bit": "qwen4-35b-oq5e-mtp",
    "qwen4": "qwen4-35b-oq4e-mtp",
    "qwen4-unsloth": "qwen4-35b-unsloth-4bit",
    "qwen3.5": "qwen3.5-35b-optiq-4bit",
    "inkling": "inkling-2-mini-oq4e-mtp",
}
SLUG_TO_ALIAS: dict[str, str] = {v: k for k, v in ALIASES.items()}

OMLX_APP_BUNDLE_ID = "app.omlx"
OMLX_APP_BOOTSTRAP_FILE = Path("~/Library/Application Support/oMLX/base-path")
ALLOY_KEY_PREFIX = "alloy_"
PLACEHOLDER_API_KEY = "omlx-local"
_AUTO_LOOPBACK_AUTH_MARKER = ".alloy-auto-loopback-auth"

NON_CHAT_MODEL_TYPES = frozenset({
    "embedding",
    "embeddings",
    "rerank",
    "reranker",
    "audio",
    "tts",
    "asr",
    "whisper",
    "speech",
})


@dataclass(frozen=True)
class OMLXAppInfo:
    path: Path
    version: str | None = None


def _read_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def venv_path(manifest: Mapping[str, Any]) -> Path:
    return Path(os.getenv("OMLX_VENV", manifest["runtime"]["venv"])).expanduser().resolve()


def is_loopback_host(host: str) -> bool:
    return host.strip().lower() in ("127.0.0.1", "localhost", "::1")


def is_loopback_url(url: str) -> bool:
    try:
        return is_loopback_host(urlparse(url).hostname or "")
    except ValueError:
        return False


def is_managed_local_key(value: Any) -> bool:
    return isinstance(value, str) and value.startswith(ALLOY_KEY_PREFIX)


def connectable_host(bind_address: str | None) -> str:
    """Normalize bind addresses (0.0.0.0, ::, localhost) to a connectable host, matching oMLX.app."""
    primary = (bind_address or "").split(",", 1)[0].strip()
    if primary.startswith("[") and primary.endswith("]"):
        primary = primary[1:-1]
    if primary.lower() in ("", "0.0.0.0", "::", "localhost", "127.0.0.1"):
        return "127.0.0.1"
    return primary


def format_http_url(host: str, port: int) -> str:
    clean = connectable_host(host)
    if ":" in clean:
        return f"http://[{clean}]:{port}"
    return f"http://{clean}:{port}"


def normalize_urls(base_url: str) -> tuple[str, str, int]:
    """Return (root_url, openai_v1_url, port)."""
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


def loopback_endpoint(url: str) -> tuple[str, int] | None:
    """Return normalized (host, port) if url targets loopback, else None."""
    try:
        parsed = urlparse(url)
        host = parsed.hostname or ""
        port = parsed.port or (443 if parsed.scheme == "https" else 8000)
    except ValueError:
        return None
    if not is_loopback_host(host):
        return None
    return connectable_host(host), port


def resolve_base_path(env: Mapping[str, str] | None = None) -> Path:
    """Resolve the shared oMLX data directory using oMLX.app's exact priority order.

    1. OMLX_BASE_PATH environment variable
    2. ~/Library/Application Support/oMLX/base-path (oMLX.app storage bootstrap file)
    3. ~/.omlx
    """
    env = os.environ if env is None else env
    if (custom := (env.get("OMLX_BASE_PATH") or "").strip()):
        return Path(custom).expanduser()
    bootstrap = OMLX_APP_BOOTSTRAP_FILE.expanduser()
    if bootstrap.is_file():
        try:
            stored = bootstrap.read_text(encoding="utf-8").strip()
            if stored:
                return Path(stored).expanduser()
        except OSError:
            pass
    return Path("~/.omlx").expanduser()


def read_settings(
    base_path: str | Path | None = None, *, env: Mapping[str, str] | None = None,
) -> dict[str, Any]:
    """Read <basePath>/settings.json safely, returning {} if missing or invalid."""
    root = Path(base_path).expanduser() if base_path is not None else resolve_base_path(env)
    try:
        data = _read_json(root / "settings.json")
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def resolve_base_url(
    *, base_path: str | Path | None = None, env: Mapping[str, str] | None = None,
) -> str:
    """Resolve the oMLX HTTP root URL from env or shared oMLX settings.json."""
    env = os.environ if env is None else env
    if (explicit := (env.get("OMLX_BASE_URL") or "").strip()):
        return explicit.rstrip("/").removesuffix("/v1")
    settings = read_settings(base_path, env=env)
    server = settings.get("server") if isinstance(settings.get("server"), dict) else {}
    host = (env.get("OMLX_HOST") or "").strip() or str(server.get("host") or "127.0.0.1")
    port_raw = (env.get("OMLX_PORT") or "").strip() or server.get("port") or 8000
    try:
        port = int(port_raw)
    except (TypeError, ValueError):
        port = 8000
    return format_http_url(host, port)


def resolve_model_dirs(
    *, base_path: str | Path | None = None, env: Mapping[str, str] | None = None,
) -> list[Path]:
    """Resolve ordered local model directories shared with oMLX.app."""
    env = os.environ if env is None else env
    if (explicit := (env.get("OMLX_MODEL_DIR") or "").strip()):
        return [Path(explicit).expanduser()]
    root = Path(base_path).expanduser() if base_path is not None else resolve_base_path(env)
    settings = read_settings(root, env=env)
    model = settings.get("model") if isinstance(settings.get("model"), dict) else {}
    dirs: list[Path] = []
    raw_dirs = model.get("model_dirs")
    if isinstance(raw_dirs, list):
        for item in raw_dirs:
            if isinstance(item, str) and item.strip():
                candidate = Path(item.strip()).expanduser()
                if candidate not in dirs:
                    dirs.append(candidate)
    if not dirs and isinstance(model.get("model_dir"), str) and model["model_dir"].strip():
        dirs.append(Path(model["model_dir"].strip()).expanduser())
    return dirs or [root / "models"]


def resolve_drafts_dir(
    *, base_path: str | Path | None = None, env: Mapping[str, str] | None = None,
) -> Path:
    env = os.environ if env is None else env
    if (explicit := (env.get("OMLX_DRAFT_DIR") or "").strip()):
        return Path(explicit).expanduser()
    root = Path(base_path).expanduser() if base_path is not None else resolve_base_path(env)
    return root / "drafts"


def find_app(roots: tuple[Path, ...] | None = None) -> OMLXAppInfo | None:
    """Locate upstream oMLX.app by CFBundleIdentifier (app.omlx)."""
    search_roots = roots or (Path("/Applications"), Path("~/Applications").expanduser())
    for root in search_roots:
        bundle = root / "oMLX.app"
        plist_path = bundle / "Contents" / "Info.plist"
        if not plist_path.is_file():
            continue
        try:
            with plist_path.open("rb") as handle:
                info = plistlib.load(handle)
        except (OSError, plistlib.InvalidFileException, ValueError):
            continue
        if info.get("CFBundleIdentifier") == OMLX_APP_BUNDLE_ID:
            ver = info.get("CFBundleShortVersionString") or info.get("CFBundleVersion")
            return OMLXAppInfo(path=bundle, version=(str(ver) if ver else None))
    return None


def find_binary(
    manifest: Mapping[str, Any], *, base_path: Path | None = None, env: Mapping[str, str] | None = None,
) -> str | None:
    """Resolve the oMLX CLI binary: OMLX_BIN > pinned venv > oMLX.app shim > PATH."""
    env = os.environ if env is None else env
    if (explicit := (env.get("OMLX_BIN") or "").strip()):
        candidate = Path(explicit).expanduser()
        return str(candidate) if candidate.is_file() else None
    root = base_path if base_path is not None else resolve_base_path(env)
    candidates = [venv_path(manifest) / "bin" / "omlx", root / "bin" / "omlx"]
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)
    return shutil.which("omlx")


def probe_health(
    base_url: str, *, timeout: float = 1.5, opener: Callable[..., Any] = urlopen,
) -> dict[str, Any] | None:
    """Return parsed /health JSON if a live oMLX server responds at base_url."""
    try:
        with opener(f"{base_url.rstrip('/')}/health", timeout=timeout) as response:
            data = json.load(response)
        if isinstance(data, dict) and data.get("status") in ("ok", "healthy"):
            return data
    except (OSError, ValueError):
        pass
    return None


def _narrow_wildcard_cors(data: dict[str, Any]) -> bool:
    if data.get("server") is None:
        data["server"] = {"cors_origins": []}
        return True
    server = data["server"]
    if isinstance(server, dict) and server.get("cors_origins") == ["*"]:
        server["cors_origins"] = []
        return True
    return False


def _write_settings_atomic(settings_path: Path, data: dict[str, Any], *, mode: int = 0o600) -> None:
    settings_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=settings_path.parent, prefix=".alloy-settings-") as tmp_dir:
        tmp_path = Path(tmp_dir) / settings_path.name
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.chmod(tmp_path, mode)
            json.dump(data, handle, indent=2)
            handle.write("\n")
        os.replace(tmp_path, settings_path)


def ensure_loopback_auth(base_path: str | Path, host: str, env: Mapping[str, str]) -> str | None:
    """Provision an Alloy API key for an unconfigured loopback server and retire legacy bypasses."""
    base = Path(base_path).expanduser()
    is_loopback = is_loopback_host(host)
    has_env_key = bool((env.get("OMLX_API_KEY") or "").strip())
    if not base.exists():
        if not is_loopback or has_env_key:
            return None
        base.mkdir(parents=True, exist_ok=True)

    fd = os.open(base, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return _ensure_loopback_auth_locked(base, is_loopback and not has_env_key)
    finally:
        os.close(fd)


def _ensure_loopback_auth_locked(base: Path, can_provision: bool) -> str | None:
    settings_path = base / "settings.json"
    marker_path = base / _AUTO_LOOPBACK_AUTH_MARKER
    legacy_bypass = marker_path.exists()
    try:
        data = _read_json(settings_path)
    except FileNotFoundError:
        data = {}
    except (OSError, ValueError):
        if legacy_bypass:
            raise
        return None
    if not isinstance(data, dict) or (data.get("auth") is not None and not isinstance(data["auth"], dict)):
        if legacy_bypass:
            raise ValueError(f"Cannot revoke legacy loopback access in {settings_path}: invalid settings")
        return None

    auth = data.get("auth") or {}
    server = data.get("server")
    configured_host = server.get("host") if isinstance(server, dict) else None
    has_non_loopback_cfg = (
        isinstance(configured_host, str) and bool(configured_host.strip()) and not is_loopback_host(configured_host)
    )
    api_key = auth.get("api_key")
    sub_keys = auth.get("sub_keys")
    has_api_key = isinstance(api_key, str) and bool(api_key.strip())
    has_sub_keys = isinstance(sub_keys, list) and bool(sub_keys)
    key = None
    changed = False

    if legacy_bypass and auth.get("skip_api_key_verification") is not False:
        auth["skip_api_key_verification"] = False
        changed = True

    if can_provision and not has_non_loopback_cfg and not has_sub_keys:
        if not has_api_key:
            key = ALLOY_KEY_PREFIX + secrets.token_urlsafe(32)
            auth.update(api_key=key, skip_api_key_verification=False, allow_unauthenticated_inference=False)
            _narrow_wildcard_cors(data)
            if isinstance(data.get("server"), dict):
                data["server"].setdefault("cors_origins", [])
            changed = True
        elif api_key.startswith(ALLOY_KEY_PREFIX):
            key = api_key
            if isinstance(server, dict) and _narrow_wildcard_cors(data):
                changed = True
            if auth.get("skip_api_key_verification") is True:
                auth["skip_api_key_verification"] = False
                changed = True

    if changed:
        data["auth"] = auth
        _write_settings_atomic(settings_path, data)
    elif key and settings_path.stat().st_mode & 0o7777 != 0o600:
        os.chmod(settings_path, 0o600)
    if legacy_bypass:
        marker_path.unlink(missing_ok=True)
    return key


def resolve_api_key(
    base_url: str, *, base_path: str | Path | None = None, env: Mapping[str, str] | None = None,
) -> str | None:
    """Use an explicit environment key or read the saved key for a loopback oMLX endpoint."""
    env = os.environ if env is None else env
    if (key := env.get("OMLX_API_KEY")) and key.strip():
        return key
    if not is_loopback_url(base_url):
        return None
    data = read_settings(base_path, env=env)
    auth = data.get("auth") if isinstance(data, dict) else None
    key = auth.get("api_key") if isinstance(auth, dict) else None
    return key if isinstance(key, str) and key.strip() else None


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


def manifest_index(manifest: Mapping[str, Any] | None) -> dict[str, dict[str, Any]]:
    if not manifest:
        return {}
    return {m["slug"]: m for m in manifest.get("models", []) if isinstance(m, dict) and m.get("slug")}


_CANONICAL_EFFORTS = ("none", "off", "minimal", "low", "medium", "high", "xhigh", "max")
_EFFORT_LIST_RE = re.compile(
    r"(?:reasoning_effort\s*(?:not\s+in|in)\s*[\(\[]|SUPPORTED_REASONING_EFFORTS\s*=\s*[\(\[])([^\)\]]+)[\)\]]"
)
_EFFORT_MAP_RE = re.compile(r"effort_map\s*=\s*\{([^}]+)\}")
_QUOTED_TOKEN_RE = re.compile(r"""['"]([a-zA-Z0-9_-]+)['"]""")
_EFFORT_MAP_ENTRY_RE = re.compile(r"""['"]([a-zA-Z0-9_-]+)['"]\s*:\s*([0-9.]+)""")


def _read_model_template_text(model_dir: Path | None) -> str:
    """Read a model's own chat template (never shared across models)."""
    if model_dir is None or not model_dir.is_dir():
        return ""
    for candidate in (
        model_dir / "chat_template.jinja",
        model_dir / "tokenizer-compat" / "chat_template.jinja",
    ):
        if candidate.is_file():
            try:
                text = candidate.read_text(encoding="utf-8", errors="replace")
                if text.strip():
                    return text
            except OSError:
                pass
    tok_cfg = model_dir / "tokenizer_config.json"
    if tok_cfg.is_file():
        try:
            raw = _read_json(tok_cfg).get("chat_template")
            if isinstance(raw, str) and raw.strip():
                return raw
        except (OSError, ValueError):
            pass
    for enc in sorted(model_dir.glob("encoding_*.py")):
        try:
            text = enc.read_text(encoding="utf-8", errors="replace")
            if text.strip():
                return text
        except OSError:
            pass
    return ""


def inspect_model_chat_template(model_dir: Path | None) -> dict[str, Any]:
    """Inspect a single model's own chat template for thinking protocol & effort levels."""
    tpl = _read_model_template_text(model_dir)
    if not tpl:
        return {
            "has_template": False,
            "has_thinking": False,
            "uses_enable_thinking": False,
            "uses_reasoning_effort": False,
            "uses_preserve_thinking": False,
            "efforts": [],
            "thinking_format": None,
        }

    uses_enable = "enable_thinking" in tpl
    uses_effort = "reasoning_effort" in tpl or "SUPPORTED_REASONING_EFFORTS" in tpl
    uses_preserve = "preserve_thinking" in tpl

    efforts: list[str] = []
    seen_values: dict[str, str] = {}
    if map_match := _EFFORT_MAP_RE.search(tpl):
        raw_pairs = _EFFORT_MAP_ENTRY_RE.findall(map_match.group(1))
        for key, val in raw_pairs:
            k = key.lower()
            if k in _CANONICAL_EFFORTS and k not in efforts:
                # Skip alias duplicates like "max": 0.99 when "xhigh": 0.99 already appeared.
                if k == "max" and val in seen_values.values():
                    continue
                efforts.append(k)
                seen_values[k] = val
    if not efforts:
        found_tokens: set[str] = set()
        for m in _EFFORT_LIST_RE.finditer(tpl):
            for tok in _QUOTED_TOKEN_RE.findall(m.group(1)):
                low = tok.lower()
                if low in _CANONICAL_EFFORTS:
                    found_tokens.add(low)
        efforts = [lvl for lvl in _CANONICAL_EFFORTS if lvl in found_tokens]

    if uses_enable or uses_preserve:
        thinking_format: str | None = "chat-template"
    elif uses_effort:
        thinking_format = "openai"
    else:
        thinking_format = None

    return {
        "has_template": True,
        "has_thinking": bool(uses_enable or uses_effort or "<think>" in tpl),
        "uses_enable_thinking": uses_enable,
        "uses_reasoning_effort": uses_effort,
        "uses_preserve_thinking": uses_preserve,
        "efforts": efforts,
        "thinking_format": thinking_format,
    }


def normalize_discovered_model(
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
    thinking_format: str | None = None,
    uses_enable_thinking: bool | None = None,
    uses_reasoning_effort: bool | None = None,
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
    is_reasoning = bool(supports_reasoning or levels or modes)
    resolved_format = thinking_format
    if resolved_format is None and is_reasoning:
        low = model_id.lower()
        cfg_low = config_model_type.lower()
        if preserve_thinking or "qwen" in low or "qwen" in cfg_low:
            resolved_format = "chat-template"
        elif "inkling" in low or "inkling" in cfg_low or (levels and not uses_enable_thinking):
            resolved_format = "openai"
        else:
            resolved_format = "chat-template"
    resolved_enable = bool(uses_enable_thinking) if uses_enable_thinking is not None else (resolved_format == "chat-template")
    resolved_effort = (
        bool(uses_reasoning_effort)
        if uses_reasoning_effort is not None
        else bool(set(lvl.lower() for lvl in levels) - {"off", "none"})
    )
    return {
        "id": model_id,
        "display_name": display_name or model_id,
        "context_window": ctx,
        "max_tokens": out_max,
        "supports_images": bool(supports_images),
        "supports_reasoning": is_reasoning,
        "reasoning_levels": levels,
        "thinking_modes": modes,
        "preserve_thinking": bool(preserve_thinking),
        "thinking_format": resolved_format,
        "uses_enable_thinking": resolved_enable,
        "uses_reasoning_effort": resolved_effort,
        "loaded": bool(loaded),
        "is_default": bool(is_default),
        "config_model_type": config_model_type,
    }


def model_entry_fallback(
    slug: str,
    manifest: Mapping[str, Any] | None = None,
    *,
    context_window: int | None = None,
) -> dict[str, Any]:
    """Construct truthful defaults when an explicitly requested slug isn't discovered yet."""
    m_entry = manifest_index(manifest).get(slug, {})
    low = slug.lower()
    is_qwen4 = "qwen4" in low
    is_inkling = "inkling" in low
    is_qwen35 = "qwen3.5" in low or "qwen3_5" in low
    is_known_reasoning = is_qwen4 or is_inkling or is_qwen35 or any(
        tag in low for tag in ("deepseek-r1", "qwq", "thinking", "reasoner", "gpt-oss", "r1-")
    )
    is_vlm = is_qwen4 or is_inkling or is_qwen35 or ("-vl" in low) or ("vlm" in low) or ("vision" in low)
    ctx = context_window or m_entry.get("context_window") or (1_048_576 if (is_qwen4 or is_inkling) else 262_144)
    if is_qwen4:
        levels = ["off", "low", "high", "xhigh"]
        t_fmt: str | None = "chat-template"
        u_enable, u_effort = True, True
    elif is_inkling:
        levels = ["none", "minimal", "low", "medium", "high", "xhigh"]
        t_fmt = "openai"
        u_enable, u_effort = False, True
    elif is_qwen35:
        levels = []
        t_fmt = "chat-template"
        u_enable, u_effort = True, False
    elif is_known_reasoning:
        levels = ["low", "medium", "high"]
        t_fmt = "openai"
        u_enable, u_effort = False, True
    else:
        levels = []
        t_fmt = None
        u_enable, u_effort = False, False
    return normalize_discovered_model(
        slug,
        context_window=ctx,
        supports_images=is_vlm,
        supports_reasoning=is_known_reasoning,
        reasoning_levels=levels,
        thinking_modes=["auto", "on_unlimit", "on_limit", "off"] if is_known_reasoning else [],
        preserve_thinking=is_qwen4,
        thinking_format=t_fmt,
        uses_enable_thinking=u_enable,
        uses_reasoning_effort=u_effort,
    )


def discover_models_from_disk(
    models_dir: Path | Sequence[Path],
    manifest: Mapping[str, Any] | None = None,
    *,
    base_path: Path | None = None,
) -> list[dict[str, Any]]:
    """Offline fallback: scan configured oMLX model_dirs/*/config.json and model_settings.json."""
    scan_dirs = [models_dir] if isinstance(models_dir, Path) else list(models_dir)
    existing_dirs = [d for d in scan_dirs if d.is_dir()]
    if not existing_dirs:
        return []

    root = base_path if base_path is not None else resolve_base_path()
    settings_file = root / "model_settings.json"
    saved_settings: dict[str, dict[str, Any]] = {}
    if settings_file.is_file():
        try:
            raw = _read_json(settings_file)
            if isinstance(raw.get("models"), dict):
                saved_settings = raw["models"]
        except (OSError, ValueError):
            pass

    m_idx = manifest_index(manifest)
    discovered_dirs: list[tuple[str, Path]] = []
    seen_slugs: set[str] = set()
    for root_dir in existing_dirs:
        for child in sorted(root_dir.iterdir()):
            if child.name.startswith(".") or not child.is_dir():
                continue
            if (child / "config.json").is_file():
                if child.name not in seen_slugs:
                    seen_slugs.add(child.name)
                    discovered_dirs.append((child.name, child))
            else:
                for nested in sorted(child.iterdir()):
                    if nested.name.startswith(".") or not nested.is_dir():
                        continue
                    slug = f"{child.name}/{nested.name}"
                    if (nested / "config.json").is_file() and slug not in seen_slugs:
                        seen_slugs.add(slug)
                        discovered_dirs.append((slug, nested))

    out: list[dict[str, Any]] = []
    for slug, model_dir in discovered_dirs:
        try:
            cfg = _read_json(model_dir / "config.json")
        except (OSError, ValueError):
            cfg = {}
        model_type = str(cfg.get("model_type") or "").lower()
        if any(bad in model_type for bad in NON_CHAT_MODEL_TYPES):
            continue

        tpl_info = inspect_model_chat_template(model_dir)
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
        is_qwen4 = "qwen4" in low or "qwen4" in model_type
        is_inkling = "inkling" in low or "inkling" in model_type
        is_qwen35 = "qwen3.5" in low or "qwen3_5" in low or "qwen3_5" in model_type
        supports_reasoning = bool(
            tpl_info["has_thinking"]
            or is_qwen4
            or is_inkling
            or is_qwen35
            or "qwen3" in model_type
            or ("deepseek" in low and "r1" in low)
            or "qwq" in low
        )
        if tpl_info["efforts"]:
            levels = list(tpl_info["efforts"])
        elif is_qwen4:
            levels = ["off", "low", "high", "xhigh"]
        elif is_inkling:
            levels = ["none", "minimal", "low", "medium", "high", "xhigh"]
        elif tpl_info["uses_reasoning_effort"]:
            levels = ["low", "medium", "high"]
        else:
            levels = []
        preserve_thinking = bool(
            ms.get("preserve_thinking")
            if ms.get("preserve_thinking") is not None
            else (tpl_info["uses_preserve_thinking"] or is_qwen4)
        )
        t_fmt = tpl_info["thinking_format"]
        if t_fmt is None and supports_reasoning:
            t_fmt = "openai" if is_inkling else "chat-template"
        out.append(normalize_discovered_model(
            slug,
            context_window=int(cfg_ctx),
            max_tokens=ms.get("max_tokens"),
            supports_images=supports_images,
            supports_reasoning=supports_reasoning,
            reasoning_levels=levels,
            thinking_modes=["auto", "on_unlimit", "on_limit", "off"] if supports_reasoning else [],
            preserve_thinking=preserve_thinking,
            thinking_format=t_fmt,
            uses_enable_thinking=tpl_info["uses_enable_thinking"] if tpl_info["has_template"] else None,
            uses_reasoning_effort=tpl_info["uses_reasoning_effort"] if tpl_info["has_template"] else None,
            is_default=bool(ms.get("is_default", False)),
            config_model_type=model_type,
        ))
    return out


def discover_models(
    base_url: str | None = None,
    *,
    models_dir: Path | Sequence[Path] | None = None,
    manifest: Mapping[str, Any] | None = None,
    opener: Callable[..., Any] = urlopen,
) -> dict[str, Any]:
    """Discover real local models from live oMLX `/admin/api/models` with offline disk fallback."""
    root_url, _, _ = normalize_urls(base_url or resolve_base_url())
    m_idx = manifest_index(manifest)

    headers = {"Accept": "application/json"}
    if api_key := resolve_api_key(root_url):
        headers["Authorization"] = f"Bearer {api_key}"
    try:
        req = Request(f"{root_url}/admin/api/models", headers=headers, method="GET")
        with opener(req, timeout=1.5) as resp:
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
            raw_path = m.get("model_path")
            tpl_info = inspect_model_chat_template(Path(str(raw_path)).expanduser()) if raw_path else {"has_template": False}
            api_levels = list(m.get("reasoning_levels") or m.get("reasoning_effort_options") or m.get("reasoning_efforts") or [])
            reasoning_levels = list(tpl_info["efforts"]) if tpl_info.get("efforts") else api_levels
            supports_reasoning = bool(
                thinking_modes
                or reasoning_levels
                or tpl_info.get("has_thinking")
                or m.get("thinking_default") is not None
                or m.get("thinking_forced")
            )
            supports_images = (mtype == "vlm") or (str(m.get("engine_type") or "").lower() == "vlm")
            preserve_thinking = bool(
                settings.get("preserve_thinking")
                if settings.get("preserve_thinking") is not None
                else (
                    tpl_info.get("uses_preserve_thinking")
                    if tpl_info.get("has_template")
                    else (m.get("preserve_thinking_default") or ("qwen4" in slug.lower()))
                )
            )
            live_out.append(normalize_discovered_model(
                slug,
                display_name=m.get("display_name") or slug,
                context_window=int(ctx),
                max_tokens=settings.get("max_tokens"),
                supports_images=supports_images,
                supports_reasoning=supports_reasoning,
                reasoning_levels=reasoning_levels,
                thinking_modes=thinking_modes,
                preserve_thinking=preserve_thinking,
                thinking_format=tpl_info.get("thinking_format"),
                uses_enable_thinking=tpl_info.get("uses_enable_thinking") if tpl_info.get("has_template") else None,
                uses_reasoning_effort=tpl_info.get("uses_reasoning_effort") if tpl_info.get("has_template") else None,
                loaded=bool(m.get("loaded", False)),
                is_default=bool(m.get("is_default", False)),
                config_model_type=str(m.get("config_model_type") or ""),
            ))
        return {"source": "live", "models": live_out}
    except (OSError, URLError, ValueError, TimeoutError):
        pass

    scan_dirs: Path | Sequence[Path] = models_dir if models_dir is not None else resolve_model_dirs()
    return {"source": "disk", "models": discover_models_from_disk(scan_dirs, manifest=manifest)}


def download_models(
    manifest: Mapping[str, Any],
    slugs: Sequence[str] | None = None,
    *,
    base_path: Path | None = None,
    env: Mapping[str, str] | None = None,
    downloader: Callable[..., Any] | None = None,
) -> list[Path]:
    """Download pinned model snapshots (and matching DFlash2 drafts) into the resolved oMLX dirs."""
    models_by_slug = {m["slug"]: m for m in manifest.get("models", [])}
    drafts_by_slug = {d["slug"]: d for d in manifest.get("drafts", [])}
    selected = list(dict.fromkeys(slugs)) if slugs else list(models_by_slug)
    if unknown := [s for s in selected if s not in models_by_slug]:
        raise ValueError(f"Unknown model slug(s): {', '.join(unknown)}")

    if downloader is None:
        from huggingface_hub import snapshot_download

        downloader = snapshot_download

    resolved_base = base_path.expanduser() if base_path is not None else resolve_base_path(env)
    models_dir = resolve_model_dirs(base_path=resolved_base, env=env)[0]
    drafts_dir = resolve_drafts_dir(base_path=resolved_base, env=env)

    def _fetch(entry: Mapping[str, Any], target: Path) -> Path:
        target.mkdir(parents=True, exist_ok=True)
        print(
            f"Downloading {entry['slug']} ({entry['repo']} @ {entry['revision'][:12]}) -> {target}",
            file=sys.stderr,
            flush=True,
        )
        downloader(repo_id=entry["repo"], revision=entry["revision"], local_dir=str(target), max_workers=8)
        (target / ".alloy-snapshot.json").write_text(
            json.dumps({"repo": entry["repo"], "revision": entry["revision"]}, indent=2) + "\n",
            encoding="utf-8",
        )
        return target

    written: list[Path] = []
    needed_drafts: set[str] = set()
    for slug in selected:
        entry = models_by_slug[slug]
        written.append(_fetch(entry, models_dir / slug))
        if draft := entry.get("dflash"):
            needed_drafts.add(str(draft))

    for draft_slug in sorted(needed_drafts):
        if draft_slug in drafts_by_slug:
            written.append(_fetch(drafts_by_slug[draft_slug], drafts_dir / draft_slug))
    return written


def build_serve_command(
    omlx_bin: str,
    *,
    base_path: Path,
    host: str,
    port: int,
    model_dir: Path,
    cache_dir: Path,
    memory_guard_args: Sequence[str],
    extra_args: Sequence[str] = (),
    cache_enabled: bool = True,
    write_through: bool = True,
    env: Mapping[str, str] | None = None,
) -> tuple[list[str], dict[str, str]]:
    """Build deterministic `(argv, env)` for launching `omlx serve`."""
    base_env = dict(os.environ if env is None else env)
    merged_env = base_env | {
        "OMLX_CACHE_ENABLED": "true" if cache_enabled else "false",
        "OMLX_HOT_CACHE_ONLY": "false",
        "OMLX_HOT_CACHE_WRITE_THROUGH": "true" if write_through else "false",
        "OMLX_MARKITDOWN_ENABLED": "false",
        "OMLX_DECODE_BURST_MAX_STEPS": base_env.get("OMLX_DECODE_BURST_MAX_STEPS", "64"),
        "OMLX_DECODE_BURST_BUDGET_SINGLE_S": base_env.get("OMLX_DECODE_BURST_BUDGET_SINGLE_S", "0.2"),
    }
    argv = [
        omlx_bin,
        "serve",
        "--base-path", str(base_path),
        "--host", host,
        "--port", str(port),
        "--model-dir", str(model_dir),
        "--paged-ssd-cache-dir", str(cache_dir),
        "--no-hf-cache",
        *memory_guard_args,
        "--max-concurrent-requests", "4",
        "--sse-keepalive-mode", "chunk",
        *extra_args,
    ]
    return argv, merged_env
