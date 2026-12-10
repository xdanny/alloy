"""Transactional configuration plan: preview hashing, file locking, bounded backups, and sync state."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile
import time
from typing import Any

from alloy.omlx import PLACEHOLDER_API_KEY, resolve_base_path


def read_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def redact_api_keys(content: str | None) -> str | None:
    if content is None:
        return None
    return re.sub(
        r'("apiKey"\s*:\s*)"((?:[^"\\]|\\.)*)"',
        lambda match: match[0] if match[2] == PLACEHOLDER_API_KEY else f'{match[1]}"<redacted>"',
        content,
    )


def _atomic_write_text(path: Path, content: str) -> None:
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.fchmod(handle.fileno(), 0o600)
            handle.write(content)
        os.replace(tmp_name, path)
    finally:
        Path(tmp_name).unlink(missing_ok=True)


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
        "before": redact_api_keys(before) if private_json else before,
        "after": redact_api_keys(content) if private_json else content,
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


def sync_state_path(target_path: Path | None = None) -> Path:
    if (override := os.getenv("ALLOY_SYNC_STATE_PATH")):
        return Path(override).expanduser()
    if (base_env := os.getenv("OMLX_BASE_PATH")):
        return Path(base_env).expanduser() / "alloy-sync-state.json"
    if target_path is not None:
        try:
            target_path.resolve().relative_to(Path.home().resolve())
        except ValueError:
            return target_path.parent / ".alloy-sync-state.json"
    return resolve_base_path() / "alloy-sync-state.json"


def read_sync_state(target_path: Path | None = None) -> dict[str, Any]:
    path = sync_state_path(target_path)
    if path.is_file():
        try:
            data = read_json(path)
            if isinstance(data, dict):
                return data
        except (OSError, ValueError):
            pass
    return {"version": 1, "clients": {}}


def record_managed_ids(client_key: str, managed_ids: list[str], *, target_path: Path | None = None) -> None:
    path = sync_state_path(target_path)
    state = read_sync_state(target_path)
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


class ConfigPlan:
    """Stages configuration file edits with preview hashing, locking, and bounded backups."""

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
        entries = [
            (str(self.snapshots[path][0]), self.snapshots[path][1], content)
            for path, content in self.writes.items()
        ]
        entries.sort(key=lambda entry: entry[0])
        preview_hash = hashlib.sha256(json.dumps(entries, separators=(",", ":")).encode("utf-8")).hexdigest()

        lock_file = None
        try:
            if not self.dry_run:
                state_key = hashlib.sha256(str(sync_state_path().resolve()).encode("utf-8")).hexdigest()[:12]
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
                    record_managed_ids(client, models, target_path=path)
            return {**result, "dry_run": self.dry_run, "preview_hash": preview_hash, "writes": writes}
        finally:
            if lock_file is not None:
                try:
                    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
                finally:
                    lock_file.close()
