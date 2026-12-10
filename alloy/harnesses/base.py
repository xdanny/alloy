"""Base Harness abstraction and shared helpers for local oMLX harness adapters."""

from __future__ import annotations

from abc import ABC, abstractmethod
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
from typing import Any
from urllib.request import Request, urlopen

from alloy import omlx
from alloy.plan import ConfigPlan, read_sync_state

_SEMVER = re.compile(
    r"(?<![\w.])v?"
    r"((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)"
    r"(?![\w-]|\.[\w.])"
)


@dataclass(frozen=True)
class EndpointState:
    """Saved oMLX endpoint + API key observed inside a harness config."""

    base_url: str
    api_key: str | None


@dataclass(frozen=True)
class SyncContext:
    """Inputs shared across harness sync operations."""

    manifest: Mapping[str, Any]
    base_url: str
    discovered_models: list[dict[str, Any]]
    model: str | None = None
    thinking: str = "high"
    context_window: int | None = None
    make_default: bool = False
    initial_model: str | None = None


@dataclass(frozen=True)
class InspectContext:
    """Inputs shared across harness status/drift inspection."""

    manifest: Mapping[str, Any]
    base_url: str
    discovered_models: list[dict[str, Any]]
    resolved_api_key: str | None
    default_model: str | None = None
    binary_finder: Callable[[str], str | None] | None = None
    version_reader: Callable[[str | None], str | None] | None = None

    @property
    def discovered_by_id(self) -> dict[str, dict[str, Any]]:
        return {m["id"]: m for m in self.discovered_models}

    @property
    def discovered_ids(self) -> list[str]:
        return [m["id"] for m in self.discovered_models]

    @property
    def legacy_manifest_ids(self) -> set[str]:
        return {
            m["slug"]
            for m in self.manifest.get("models", [])
            if isinstance(m, dict) and m.get("slug")
        }


@dataclass(frozen=True)
class LaunchContext:
    """Inputs for generating a harness launch command and environment."""

    manifest: Mapping[str, Any]
    model: str
    base_url: str = "http://127.0.0.1:8000"
    thinking: str = "high"
    context_window: int = 1_048_576
    opus_model: str | None = None
    sonnet_model: str | None = None
    haiku_model: str | None = None
    cross_session: bool = False
    cwd: str | None = None
    extra_args: tuple[str, ...] = ()
    binary_finder: Callable[[str], str | None] | None = None
    repo_root: Path = field(default_factory=lambda: omlx.ROOT)


def parse_semver(raw: str | None) -> str | None:
    match = _SEMVER.search(raw or "")
    return match.group(1) if match else None


def compare_versions(installed: str | None, latest: str | None) -> bool:
    installed_ver = parse_semver(installed)
    latest_ver = parse_semver(latest)
    if installed_ver is None or latest_ver is None:
        return False
    try:
        installed_core = tuple(map(int, installed_ver.split("-", 1)[0].split(".")))
        latest_core = tuple(map(int, latest_ver.split("-", 1)[0].split(".")))
        return latest_core > installed_core
    except ValueError:
        return False


def find_executable(name: str, candidates: tuple[str, ...] = ()) -> str | None:
    for raw in candidates:
        candidate = Path(raw).expanduser()
        try:
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
        except OSError:
            continue
    if found := shutil.which(name):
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


def read_binary_version(binary: str | None) -> str | None:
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


def shell_api_key(base_url: str, repo_root: Path = omlx.ROOT) -> str:
    """Emit a shell substitution that resolves the local oMLX API key at launch without embedding secrets."""
    code = (
        "import sys; sys.path.insert(0, sys.argv[1]); "
        "from alloy.omlx import resolve_api_key; print(resolve_api_key(sys.argv[2]) or 'omlx')"
    )
    command = shlex.join([sys.executable, "-c", code, str(repo_root), base_url])
    return f'"$({command})"'


def compute_catalog_drift(
    *,
    configured_ctx: Mapping[str, int | None],
    discovered_by_id: Mapping[str, dict[str, Any]],
    managed_pool: set[str],
    default_omlx_slug: str | None = None,
    configured_api_key: str | None = None,
    expected_api_key: str | None = None,
    is_loopback: bool = True,
) -> dict[str, Any]:
    configured_ids = set(configured_ctx.keys())
    discovered_ids = set(discovered_by_id.keys())
    added = sorted(discovered_ids - configured_ids)
    removed = sorted((configured_ids & managed_pool) - discovered_ids)
    updated = sorted(
        mid
        for mid in (configured_ids & discovered_ids)
        if configured_ctx[mid] is not None
        and int(configured_ctx[mid] or 0) != int(discovered_by_id[mid]["context_window"])
    )
    deleted_default = (
        default_omlx_slug
        if (default_omlx_slug and discovered_by_id and default_omlx_slug not in discovered_by_id)
        else None
    )
    auth_drift = bool(
        (expected_api_key and configured_api_key != expected_api_key)
        or (not is_loopback and not expected_api_key and omlx.is_managed_local_key(configured_api_key))
    )
    return {
        "has_drift": bool(added or removed or updated or deleted_default or auth_drift),
        "auth_drift": auth_drift,
        "added": added,
        "removed": removed,
        "updated": updated,
        "deleted_default": deleted_default,
    }


def resolve_provider_api_key(
    existing_key: Any,
    base_url: str,
    *,
    placeholder: str | None = omlx.PLACEHOLDER_API_KEY,
) -> str | None:
    """Resolve the API key to write for a harness provider without leaking local keys to remote URLs."""
    if resolved := omlx.resolve_api_key(base_url):
        return resolved
    if omlx.is_managed_local_key(existing_key) and not omlx.is_loopback_url(base_url):
        return placeholder
    if isinstance(existing_key, str) and existing_key:
        return existing_key
    return placeholder


class Harness(ABC):
    """Deep adapter seam for a coding harness that talks to local oMLX."""

    id: str
    sync_id: str
    aliases: tuple[str, ...] = ()
    display_name: str
    protocol: str
    binary_candidates: tuple[str, ...] = ()
    npm_package: str | None = None
    install_hint: str = ""
    supports_sync: bool = False
    supports_mcp: bool = False

    def find_binary(self) -> str | None:
        return find_executable(self.id, self.binary_candidates)

    def update_command(self, binary: str | None) -> str | None:
        if not self.npm_package:
            return None
        parts: tuple[str, ...] = ()
        if binary:
            path = Path(binary)
            try:
                path = path.resolve()
            except (OSError, RuntimeError):
                pass
            parts = path.parts
        npm_cmd = f"npm install -g {self.npm_package}@latest"
        if "node_modules" in parts:
            return npm_cmd
        if self.id == "claude":
            return "claude update"
        if "Cellar" in parts or "Caskroom" in parts:
            return f"brew upgrade {self.id}"
        if self.id == "opencode":
            return "opencode upgrade"
        return npm_cmd

    def check_update(
        self,
        *,
        timeout: float = 3.0,
        binary_finder: Callable[[str], str | None] | None = None,
        version_reader: Callable[[str | None], str | None] | None = None,
        opener: Callable[..., Any] = urlopen,
    ) -> dict[str, Any]:
        binary = binary_finder(self.id) if binary_finder else self.find_binary()
        version_raw = version_reader(binary) if version_reader else read_binary_version(binary)
        installed = parse_semver(version_raw)
        result: dict[str, Any] = {
            "id": self.id,
            "installed_version": installed,
            "latest_version": None,
            "update_available": False,
            "update_command": self.update_command(binary),
            "status": "not_installed",
            "note": None,
        }
        if binary is None or not self.npm_package:
            return result

        result["status"] = "unavailable"
        request = Request(
            f"https://registry.npmjs.org/{self.npm_package}/latest",
            headers={"Accept": "application/json"},
        )
        try:
            with opener(request, timeout=timeout) as response:
                payload = json.load(response)
        except (OSError, HTTPException, ValueError, OverflowError, RecursionError):
            return result

        version = payload.get("version") if isinstance(payload, dict) else None
        latest = parse_semver(version) if isinstance(version, str) else None
        if latest is not None:
            result["latest_version"] = latest
            if installed is not None:
                update_available = compare_versions(installed, latest)
                result["update_available"] = update_available
                result["status"] = "update_available" if update_available else "up_to_date"
        return result

    def _prune_pool(self, manifest: Mapping[str, Any], state_target: Path) -> set[str]:
        state = read_sync_state(state_target)
        prev = set(state.get("clients", {}).get(self.sync_id, {}).get("managed_ids", []))
        legacy = {
            m["slug"]
            for m in manifest.get("models", [])
            if isinstance(m, dict) and m.get("slug")
        }
        return prev | legacy

    def _target_models(self, ctx: SyncContext) -> dict[str, dict[str, Any]]:
        targets: dict[str, dict[str, Any]] = {info["id"]: dict(info) for info in ctx.discovered_models}
        if ctx.model and ctx.model not in targets:
            targets[ctx.model] = omlx.model_entry_fallback(ctx.model, ctx.manifest, context_window=ctx.context_window)
        elif ctx.model and ctx.context_window:
            targets[ctx.model] = {**targets[ctx.model], "context_window": int(ctx.context_window)}
        return targets

    def _resolve_binary_and_version(self, ctx: InspectContext) -> tuple[str | None, str | None]:
        binary = ctx.binary_finder(self.id) if ctx.binary_finder else self.find_binary()
        version = ctx.version_reader(binary) if ctx.version_reader else read_binary_version(binary)
        return binary, version

    def is_configured(self) -> bool:
        """Whether this harness currently has an oMLX configuration managed by Alloy."""
        return False

    def read_endpoint_state(self) -> EndpointState | None:
        """Return persisted oMLX endpoint + API key if this harness stores one on disk."""
        return None

    def plan_sync(self, plan: ConfigPlan, ctx: SyncContext) -> dict[str, Any]:
        raise ValueError(f"Harness does not support config sync: {self.id}")

    def plan_mcp(self, plan: ConfigPlan, *, base_url: str, repo_root: Path = omlx.ROOT) -> dict[str, Any]:
        raise ValueError(f"Auto MCP registration is not supported for client: {self.id}")

    def build_launch_command(self, ctx: LaunchContext) -> dict[str, Any]:
        raise ValueError(f"Launch command generation is not supported for client: {self.id}")

    @abstractmethod
    def inspect(self, ctx: InspectContext) -> dict[str, Any]:
        """Return full inspection payload (binary, models, defaults, drift, MCP)."""
