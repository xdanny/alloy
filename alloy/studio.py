"""JSON studio CLI facade, MCP verification, and backward-compatible harness helpers."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from typing import Any
from urllib.request import urlopen

from alloy import harnesses, omlx
from alloy.harnesses import (
    HARNESSES,
    compare_versions as _compare_versions,
    compute_catalog_drift as _compute_catalog_drift,
    find_executable,
    parse_semver as _parse_semver,
    read_binary_version as _binary_version,
)
from alloy.omlx import (
    ALIASES,
    ROOT,
    SLUG_TO_ALIAS,
    compute_hardware_serve_defaults,
    model_entry_fallback as _model_entry_fallback,
    normalize_discovered_model as _normalize_discovered_model,
    normalize_urls as _normalize_urls,
    resolve_base_url,
    venv_path as _venv,
)
from alloy.plan import (
    ConfigPlan as _ConfigurationPlan,
    ConfigurationPreviewChanged,
    read_json as _read_json,
    read_sync_state as _read_sync_state,
    record_managed_ids as _record_managed_ids,
    sync_state_path as _sync_state_path,
)

BRIDGE_VERSION = 1

BINARY_CANDIDATES: dict[str, list[str]] = {
    h.id: list(h.binary_candidates) for h in HARNESSES
}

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


def _envelope_ok(data: Any) -> dict[str, Any]:
    return {"bridge": BRIDGE_VERSION, "ok": True, "data": data}


def _envelope_err(code: str, message: str, hint: str = "") -> dict[str, Any]:
    return {"bridge": BRIDGE_VERSION, "ok": False, "error": {"code": code, "message": message, "hint": hint}}


def _emit(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _find_binary(name: str) -> str | None:
    return find_executable(name, tuple(BINARY_CANDIDATES.get(name, ())))


def _update_command(client_id: str, binary: str | None) -> str | None:
    return harnesses.get_harness(client_id).update_command(binary)


def discover_local_models(
    base_url: str = "http://127.0.0.1:8000",
    *,
    models_dir: Path | None = None,
    manifest: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return omlx.discover_models(base_url, models_dir=models_dir, manifest=manifest, opener=urlopen)


def check_client_updates(*, clients: list[str] | None = None, timeout: float = 3.0) -> dict[str, Any]:
    return harnesses.check_updates(
        clients=clients,
        timeout=timeout,
        binary_finder=_find_binary,
        version_reader=_binary_version,
        opener=urlopen,
        clock=time.time,
    )


def configure_pi(
    manifest: dict[str, Any],
    *,
    model: str | None = None,
    thinking: str = "high",
    base_url: str = "http://127.0.0.1:8000",
    make_default: bool = False,
    dry_run: bool = False,
    discovered_models: list[dict[str, Any]] | None = None,
    initial_model: str | None = None,
    expected_hash: str | None = None,
    _plan: _ConfigurationPlan | None = None,
) -> dict[str, Any]:
    return harnesses.configure_harness(
        manifest,
        client="pi",
        model=model,
        thinking=thinking,
        base_url=base_url,
        make_default=make_default,
        dry_run=dry_run,
        discovered_models=discovered_models,
        initial_model=initial_model,
        expected_hash=expected_hash,
        plan=_plan,
        discover_fn=discover_local_models,
    )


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
    return harnesses.configure_harness(
        manifest,
        client="opencode",
        model=model,
        context_window=context_window,
        base_url=base_url,
        make_default=make_default,
        dry_run=dry_run,
        discovered_models=discovered_models,
        expected_hash=expected_hash,
        plan=_plan,
        discover_fn=discover_local_models,
    )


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
    return harnesses.configure_harness(
        manifest,
        client="codex-profile",
        model=model,
        thinking=thinking,
        context_window=context_window,
        base_url=base_url,
        dry_run=dry_run,
        discovered_models=discovered_models,
        initial_model=initial_model,
        expected_hash=expected_hash,
        plan=_plan,
        discover_fn=discover_local_models,
    )


def configure_client(
    manifest: dict[str, Any],
    *,
    client: str,
    model: str | None = None,
    thinking: str = "high",
    context_window: int | None = None,
    base_url: str = "http://127.0.0.1:8000",
    make_default: bool = False,
    dry_run: bool = False,
    expected_hash: str | None = None,
) -> dict[str, Any]:
    return harnesses.configure_harness(
        manifest,
        client=client,
        model=model,
        thinking=thinking,
        context_window=context_window,
        base_url=base_url,
        make_default=make_default,
        dry_run=dry_run,
        expected_hash=expected_hash,
        discover_fn=discover_local_models,
    )


def sync_clients(
    manifest: dict[str, Any],
    *,
    clients: list[str] | None = None,
    preferred_model: str | None = None,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
    expected_hash: str | None = None,
) -> dict[str, Any]:
    return harnesses.sync_harnesses(
        manifest,
        clients=clients,
        preferred_model=preferred_model,
        base_url=base_url,
        dry_run=dry_run,
        expected_hash=expected_hash,
        discover_fn=discover_local_models,
    )


def _collect_clients(
    manifest: dict[str, Any],
    *,
    default_model: str | None = None,
    base_url: str | None = None,
    only_clients: list[str] | None = None,
) -> dict[str, Any]:
    return harnesses.inspect_clients(
        manifest,
        default_model=default_model,
        base_url=base_url,
        only_clients=only_clients,
        discover_fn=discover_local_models,
        binary_finder=_find_binary,
        version_reader=_binary_version,
    )


def configure_mcp(
    *,
    client: str,
    base_url: str = "http://127.0.0.1:8000",
    dry_run: bool = False,
    expected_hash: str | None = None,
) -> dict[str, Any]:
    return harnesses.configure_mcp(
        client=client, base_url=base_url, dry_run=dry_run, expected_hash=expected_hash, repo_root=ROOT,
    )


def _build_command(
    manifest: dict[str, Any],
    *,
    client: str,
    model: str,
    thinking: str = "high",
    context_window: int = 1_048_576,
    base_url: str = "http://127.0.0.1:8000",
    opus_model: str | None = None,
    sonnet_model: str | None = None,
    haiku_model: str | None = None,
    cross_session: bool = False,
    cwd: str | None = None,
) -> dict[str, Any]:
    return harnesses.build_launch_command(
        manifest,
        client=client,
        model=model,
        thinking=thinking,
        context_window=context_window,
        base_url=base_url,
        opus_model=opus_model,
        sonnet_model=sonnet_model,
        haiku_model=haiku_model,
        cross_session=cross_session,
        cwd=cwd,
        binary_finder=_find_binary,
        repo_root=ROOT,
    )


def _collect_info(manifest: dict[str, Any], *, probe_runtime: bool) -> dict[str, Any]:
    base_path = omlx.resolve_base_path()
    model_dirs = omlx.resolve_model_dirs(base_path=base_path)
    models_dir = model_dirs[0]
    drafts_dir = omlx.resolve_drafts_dir(base_path=base_path)
    venv = _venv(manifest)
    omlx_app = omlx.find_app()

    drafts_present: list[dict[str, Any]] = []
    if drafts_dir.is_dir():
        for item in sorted(drafts_dir.iterdir()):
            if item.is_dir() and (item / "config.json").is_file():
                drafts_present.append({"slug": item.name, "path": str(item)})

    models_info = []
    for entry in manifest["models"]:
        slug = entry["slug"]
        target = next((d / slug for d in model_dirs if (d / slug / "config.json").is_file()), models_dir / slug)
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
        "omlx_base_path": str(base_path),
        "omlx_base_url": resolve_base_url(base_path=base_path),
        "omlx_app": {"path": str(omlx_app.path), "version": omlx_app.version} if omlx_app else None,
        "omlx_venv": str(venv),
        "omlx_bin": omlx.find_binary(manifest, base_path=base_path) or str(venv / "bin" / "omlx"),
        "models_dir": str(models_dir),
        "model_dirs": [str(d) for d in model_dirs],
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
        {"name": t.get("name", ""), "description": t.get("description", ""), "input_schema": t.get("inputSchema") or {}}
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


def add_studio_subparser(subparsers: Any, manifest: dict[str, Any], *, hidden: bool = False) -> None:
    """Register `alloy studio ...` subcommands."""
    default_base_url = resolve_base_url()
    if hidden:
        studio = subparsers.add_parser("studio")
    else:
        studio = subparsers.add_parser("studio", help="JSON harness sync, MCP verification, and update-check commands")
    sc = studio.add_subparsers(dest="studio_command", required=True)

    info = sc.add_parser("info", help="Return manifest, profiles, drafts, and paths as JSON")
    info.add_argument("--probe-runtime", action="store_true")
    info.add_argument("--json", action="store_true", default=True)
    info.set_defaults(studio_run=lambda a: _emit(_envelope_ok(_collect_info(manifest, probe_runtime=a.probe_runtime))))

    clients = sc.add_parser("clients", help="Inspect Pi, Codex, OpenCode, and Claude Code status")
    clients.add_argument("--clients", nargs="*", choices=tuple(BINARY_CANDIDATES), default=None)
    clients.add_argument("--default-model", default=None)
    clients.add_argument("--base-url", default=default_base_url)
    clients.add_argument("--json", action="store_true", default=True)
    clients.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        _collect_clients(manifest, default_model=a.default_model, base_url=a.base_url, only_clients=a.clients)
    )))

    updates = sc.add_parser("check-updates", help="Check installed harness CLI versions against npm")
    updates.add_argument("--clients", nargs="*", choices=tuple(BINARY_CANDIDATES), default=None)
    updates.add_argument("--timeout", type=float, default=3.0)
    updates.add_argument("--json", action="store_true", default=True)
    updates.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        check_client_updates(clients=a.clients, timeout=a.timeout)
    )))

    cfg = sc.add_parser("configure", help="Safely configure Pi, OpenCode, or Codex profile (supports --dry-run)")
    cfg.add_argument("client", choices=("pi", "opencode", "codex-profile"))
    cfg.add_argument("--model", default=None)
    cfg.add_argument("--thinking", default="high")
    cfg.add_argument("--context", type=int, default=None)
    cfg.add_argument("--base-url", default=default_base_url)
    cfg.add_argument("--make-default", action="store_true")
    cfg.add_argument("--dry-run", action="store_true")
    cfg.add_argument("--expected-hash")
    cfg.add_argument("--json", action="store_true", default=True)
    cfg.set_defaults(studio_run=lambda a: _emit(_envelope_ok(configure_client(
        manifest,
        client=a.client,
        model=ALIASES.get(a.model, a.model) if a.model else None,
        thinking=a.thinking,
        context_window=a.context,
        base_url=a.base_url,
        make_default=a.make_default,
        dry_run=a.dry_run,
        expected_hash=a.expected_hash,
    ))))

    sync = sc.add_parser("sync", help="Sync local models for selected or already-configured harnesses")
    sync.add_argument("--clients", nargs="*", default=None)
    sync.add_argument("--model", default=None)
    sync.add_argument("--base-url", default=default_base_url)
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
    mcp_cfg.add_argument("--base-url", default=default_base_url)
    mcp_cfg.add_argument("--dry-run", action="store_true")
    mcp_cfg.add_argument("--expected-hash")
    mcp_cfg.add_argument("--json", action="store_true", default=True)
    mcp_cfg.set_defaults(studio_run=lambda a: _emit(_envelope_ok(
        configure_mcp(client=a.client, base_url=a.base_url, dry_run=a.dry_run, expected_hash=a.expected_hash)
    )))

    mcp_ver = sc.add_parser("verify-mcp", help="Verify Alloy stdio MCP server handshake and alloy_status tool")
    mcp_ver.add_argument("--base-url", default=default_base_url)
    mcp_ver.add_argument("--json", action="store_true", default=True)

    def _run_verify_mcp(a: argparse.Namespace) -> None:
        res = verify_mcp(base_url=a.base_url)
        _emit(_envelope_ok(res))
        if not res["ok"]:
            raise SystemExit(1)

    mcp_ver.set_defaults(studio_run=_run_verify_mcp)

    cmd = sc.add_parser("command", help="Build exact launch command and env for a harness")
    cmd.add_argument("client", choices=("codex", "pi", "opencode", "claude"))
    cmd.add_argument("--model", required=True)
    cmd.add_argument("--thinking", default="high")
    cmd.add_argument("--context", type=int, default=1_048_576)
    cmd.add_argument("--base-url", default=default_base_url)
    cmd.add_argument("--opus", default=None)
    cmd.add_argument("--sonnet", default=None)
    cmd.add_argument("--haiku", default=None)
    cmd.add_argument("--cross-session", action="store_true")
    cmd.add_argument("--cwd", default=None)
    cmd.add_argument("--json", action="store_true", default=True)
    cmd.set_defaults(studio_run=lambda a: _emit(_envelope_ok(_build_command(
        manifest,
        client=a.client,
        model=ALIASES.get(a.model, a.model),
        thinking=a.thinking,
        context_window=a.context,
        base_url=a.base_url,
        opus_model=ALIASES.get(a.opus, a.opus) if a.opus else None,
        sonnet_model=ALIASES.get(a.sonnet, a.sonnet) if a.sonnet else None,
        haiku_model=ALIASES.get(a.haiku, a.haiku) if a.haiku else None,
        cross_session=a.cross_session,
        cwd=a.cwd,
    ))))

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
