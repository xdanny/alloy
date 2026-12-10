"""Harness registry and cross-harness orchestrators (sync, auth reconcile, inspect, MCP, launch)."""

from __future__ import annotations

from collections.abc import Callable, Mapping
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import time
from typing import Any
from urllib.request import urlopen

from alloy import omlx
from alloy.harnesses.base import (
    EndpointState,
    Harness,
    InspectContext,
    LaunchContext,
    SyncContext,
    compare_versions,
    compute_catalog_drift,
    find_executable,
    parse_semver,
    read_binary_version,
    resolve_provider_api_key,
    shell_api_key,
)
from alloy.harnesses.claude import ClaudeHarness
from alloy.harnesses.codex import CodexHarness
from alloy.harnesses.opencode import OpenCodeHarness
from alloy.harnesses.pi import PiHarness
from alloy.plan import ConfigPlan

CODEX = CodexHarness()
PI = PiHarness()
OPENCODE = OpenCodeHarness()
CLAUDE = ClaudeHarness()

HARNESSES: tuple[Harness, ...] = (CODEX, PI, OPENCODE, CLAUDE)

_BY_NAME: dict[str, Harness] = {}
for _harness in HARNESSES:
    for _key in (_harness.id, _harness.sync_id, *_harness.aliases):
        _BY_NAME[_key] = _harness

__all__ = [
    "CLAUDE",
    "CODEX",
    "HARNESSES",
    "OPENCODE",
    "PI",
    "EndpointState",
    "Harness",
    "InspectContext",
    "LaunchContext",
    "SyncContext",
    "all_harnesses",
    "build_launch_command",
    "check_updates",
    "compare_versions",
    "compute_catalog_drift",
    "configure_harness",
    "configure_mcp",
    "find_executable",
    "get_harness",
    "inspect_clients",
    "parse_semver",
    "read_binary_version",
    "reconcile_loopback_auth",
    "resolve_provider_api_key",
    "shell_api_key",
    "sync_harnesses",
]


def all_harnesses() -> tuple[Harness, ...]:
    return HARNESSES


def get_harness(name: str) -> Harness:
    try:
        return _BY_NAME[name]
    except KeyError as exc:
        raise ValueError(f"Unsupported client: {name}") from exc


def configure_harness(
    manifest: Mapping[str, Any],
    *,
    client: str,
    model: str | None = None,
    thinking: str = "high",
    context_window: int | None = None,
    base_url: str | None = None,
    make_default: bool = False,
    dry_run: bool = False,
    discovered_models: list[dict[str, Any]] | None = None,
    initial_model: str | None = None,
    expected_hash: str | None = None,
    plan: ConfigPlan | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Configure a single harness against local oMLX."""
    harness = get_harness(client)
    resolved_base = base_url or omlx.resolve_base_url()
    discover = discover_fn or omlx.discover_models
    models = discovered_models if discovered_models is not None else discover(resolved_base, manifest=manifest)["models"]
    active_plan = plan or ConfigPlan(dry_run=dry_run, expected_hash=expected_hash)
    ctx = SyncContext(
        manifest=manifest,
        base_url=resolved_base,
        discovered_models=models,
        model=model,
        thinking=thinking,
        context_window=context_window,
        make_default=make_default,
        initial_model=initial_model,
    )
    result = harness.plan_sync(active_plan, ctx)
    result.pop("warnings", None)
    return result if plan is not None else active_plan.finish(result)


def sync_harnesses(
    manifest: Mapping[str, Any],
    *,
    clients: list[str] | None = None,
    preferred_model: str | None = None,
    base_url: str | None = None,
    dry_run: bool = False,
    expected_hash: str | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Sync live local models across selected (or already-configured) harnesses."""
    resolved_base = base_url or omlx.resolve_base_url()
    discover = discover_fn or omlx.discover_models
    discovery = discover(resolved_base, manifest=manifest)
    discovered = discovery["models"]
    live_ids = {m["id"] for m in discovered}
    initial_model = preferred_model if preferred_model in live_ids else None

    targets = (
        [h.sync_id for h in HARNESSES if h.supports_sync and h.is_configured()]
        if clients is None
        else list(clients)
    )

    plan = ConfigPlan(dry_run=dry_run, expected_hash=expected_hash)
    synced: list[str] = []
    skipped: list[str] = []
    warnings: list[str] = []

    seen: set[str] = set()
    for raw_target in targets:
        harness = _BY_NAME.get(raw_target)
        if harness is None or not harness.supports_sync:
            skipped.append(raw_target)
            continue
        if harness.sync_id in seen:
            continue
        seen.add(harness.sync_id)
        ctx = SyncContext(
            manifest=manifest,
            base_url=resolved_base,
            discovered_models=discovered,
            initial_model=initial_model,
        )
        res = harness.plan_sync(plan, ctx)
        warnings.extend(res.get("warnings") or [])
        synced.append(harness.sync_id)

    return plan.finish({
        "client": "sync",
        "source": discovery["source"],
        "discovered_models": [m["id"] for m in discovered],
        "synced_clients": synced,
        "skipped_clients": skipped,
        "warnings": warnings,
    })


def reconcile_loopback_auth(
    manifest: Mapping[str, Any],
    base_url: str,
    *,
    env: Mapping[str, str] | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
) -> list[str]:
    """Re-sync any configured harness whose saved loopback key drifted from oMLX settings."""
    target = omlx.loopback_endpoint(base_url)
    expected_key = omlx.resolve_api_key(base_url, env=env)
    if target is None or not expected_key:
        return []

    drifted = [
        h.sync_id
        for h in HARNESSES
        if h.supports_sync
        and (state := h.read_endpoint_state()) is not None
        and omlx.loopback_endpoint(state.base_url) == target
        and state.api_key != expected_key
    ]
    if not drifted:
        return []
    sync_harnesses(manifest, clients=drifted, base_url=base_url, dry_run=False, discover_fn=discover_fn)
    return drifted


def inspect_clients(
    manifest: Mapping[str, Any],
    *,
    default_model: str | None = None,
    base_url: str | None = None,
    only_clients: list[str] | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
    binary_finder: Callable[[str], str | None] | None = None,
    version_reader: Callable[[str | None], str | None] | None = None,
) -> dict[str, Any]:
    """Inspect harnesses and compute catalog/auth drift."""
    selected = set(only_clients) if only_clients is not None else {h.id for h in HARNESSES}
    resolved_base = base_url or omlx.resolve_base_url()
    resolved_key = omlx.resolve_api_key(resolved_base)
    discover = discover_fn or omlx.discover_models
    discovery = discover(resolved_base, manifest=manifest)
    ctx = InspectContext(
        manifest=manifest,
        base_url=resolved_base,
        discovered_models=discovery["models"],
        resolved_api_key=resolved_key,
        default_model=default_model,
        binary_finder=binary_finder,
        version_reader=version_reader,
    )

    clients: dict[str, Any] = {}
    for harness in HARNESSES:
        if harness.id not in selected:
            continue
        status = harness.inspect(ctx)
        status["clean_version"] = parse_semver(status["version"])
        status["update_command"] = harness.update_command(status["binary"])
        clients[harness.id] = status

    return {
        "clients": clients,
        "discovered_models": ctx.discovered_ids,
        "discovery_source": discovery["source"],
    }


def configure_mcp(
    *,
    client: str,
    base_url: str | None = None,
    dry_run: bool = False,
    expected_hash: str | None = None,
    repo_root: Path = omlx.ROOT,
) -> dict[str, Any]:
    """Register the `alloy` stdio MCP server in a harness that supports automatic MCP config."""
    harness = _BY_NAME.get(client)
    if harness is None or not harness.supports_mcp:
        raise ValueError(f"Auto MCP registration is not supported for client: {client}")
    plan = ConfigPlan(dry_run=dry_run, expected_hash=expected_hash)
    res = harness.plan_mcp(plan, base_url=base_url or omlx.resolve_base_url(), repo_root=repo_root)
    return plan.finish(res)


def configure_mcp_many(
    clients: Sequence[str] | None = None,
    *,
    base_url: str | None = None,
    dry_run: bool = False,
    expected_hash: str | None = None,
    repo_root: Path = omlx.ROOT,
    binary_finder: Callable[[str], str | None] | None = None,
) -> dict[str, Any]:
    """Register Alloy MCP across one or more MCP-capable harnesses in one atomic ConfigPlan."""
    resolved_url = base_url or omlx.resolve_base_url()
    if clients is None:
        selected = [
            h for h in HARNESSES
            if h.supports_mcp and ((binary_finder(h.id) if binary_finder else h.find_binary()) is not None)
        ]
    else:
        selected = []
        seen: set[str] = set()
        for raw in clients:
            h = get_harness(raw)
            if not h.supports_mcp:
                raise ValueError(f"Harness {raw!r} does not support Alloy MCP registration")
            if h.id not in seen:
                selected.append(h)
                seen.add(h.id)

    plan = ConfigPlan(dry_run=dry_run, expected_hash=expected_hash)
    configured_clients: list[str] = []
    for h in selected:
        h.plan_mcp(plan, base_url=resolved_url, repo_root=repo_root)
        configured_clients.append(h.id)
    return plan.finish({"clients": configured_clients, "base_url": resolved_url})


def build_launch_command(
    manifest: Mapping[str, Any],
    *,
    client: str,
    model: str,
    thinking: str = "high",
    context_window: int = 1_048_576,
    base_url: str | None = None,
    opus_model: str | None = None,
    sonnet_model: str | None = None,
    haiku_model: str | None = None,
    cross_session: bool = False,
    cwd: str | None = None,
    extra_args: tuple[str, ...] = (),
    binary_finder: Callable[[str], str | None] | None = None,
    repo_root: Path = omlx.ROOT,
) -> dict[str, Any]:
    harness = get_harness(client)
    ctx = LaunchContext(
        manifest=manifest,
        model=model,
        base_url=base_url or omlx.resolve_base_url(),
        thinking=thinking,
        context_window=context_window,
        opus_model=opus_model,
        sonnet_model=sonnet_model,
        haiku_model=haiku_model,
        cross_session=cross_session,
        cwd=cwd,
        extra_args=extra_args,
        binary_finder=binary_finder,
        repo_root=repo_root,
    )
    return harness.build_launch_command(ctx)


def check_updates(
    *,
    clients: list[str] | None = None,
    timeout: float = 3.0,
    binary_finder: Callable[[str], str | None] | None = None,
    version_reader: Callable[[str | None], str | None] | None = None,
    opener: Callable[..., Any] = urlopen,
    clock: Callable[[], float] = time.time,
) -> dict[str, Any]:
    """Check installed harness CLI versions against npm."""
    requested = [h.id for h in HARNESSES] if clients is None else clients
    selected = [
        _BY_NAME[cid]
        for cid in dict.fromkeys(requested)
        if cid in _BY_NAME
    ]
    with ThreadPoolExecutor(max_workers=4) as executor:
        pending = {
            h.id: executor.submit(
                h.check_update,
                timeout=timeout,
                binary_finder=binary_finder,
                version_reader=version_reader,
                opener=opener,
            )
            for h in selected
        }
        updates = {cid: future.result() for cid, future in pending.items()}
    return {"updates": updates, "checked_at": int(clock())}
