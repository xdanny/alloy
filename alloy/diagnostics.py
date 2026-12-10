"""Structured system, oMLX, model, and harness diagnostics with safe auto-repair."""

from __future__ import annotations

from collections.abc import Callable, Mapping
import json
import os
from pathlib import Path
import platform
import subprocess
from typing import Any

from alloy import harnesses, omlx, profiles
from alloy.plan import read_json

RUNTIME_PROBE = (
    "from importlib.metadata import distribution, version; import json, mlx.core as mlx; "
    "from omlx.custom_kernels import native_kernel_status; p=distribution('omlx'); "
    "src=json.loads(p.read_text('direct_url.json') or '{}'); "
    "print(json.dumps({'omlx': p.version, 'revision': src.get('vcs_info', {}).get('commit_id'), "
    "'mlx': mlx.__version__, 'kernels': native_kernel_status(), "
    "'xgrammar': version('xgrammar'), 'tiktoken': version('tiktoken')}))"
)


def capture_command(*command: str) -> str:
    try:
        res = subprocess.run(
            command,
            capture_output=True,
            text=True,
            timeout=15,
            env=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"},
            check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise RuntimeError((exc.stderr or exc.stdout or "").strip() or str(exc)) from exc
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(str(exc)) from exc
    return (res.stdout or res.stderr).strip()


def probe_runtime(python: Path) -> dict[str, Any]:
    return json.loads(capture_command(str(python), "-c", RUNTIME_PROBE))


def runtime_matches(info: Mapping[str, Any], runtime: Mapping[str, Any]) -> bool:
    kernels = info.get("kernels") or {}
    return (
        info.get("revision") == runtime.get("revision")
        and info.get("mlx") == runtime.get("mlx")
        and bool(kernels)
        and all(bool(item.get("available")) for item in kernels.values() if isinstance(item, Mapping))
    )


def snapshot_status(target: Path, entry: Mapping[str, Any]) -> str:
    if not (target / "config.json").is_file():
        return "missing"
    marker = None
    for marker_name in (".alloy-snapshot.json", ".codex-mlx-bench-snapshot.json"):
        try:
            marker = read_json(target / marker_name)
            break
        except (OSError, ValueError):
            continue
    expected = {k: entry[k] for k in ("repo", "revision")}
    return "pinned" if marker == expected else "present_unverified"


def _probe_hardware() -> dict[str, Any]:
    system, arch = platform.system(), platform.machine()
    chip = None
    ram_gb: float | None = None
    if (system, arch) == ("Darwin", "arm64"):
        try:
            lines = capture_command("sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize").splitlines()
            if len(lines) >= 2:
                chip = lines[0].strip()
                ram_gb = round(int(lines[1]) / (2**30), 2)
        except (RuntimeError, ValueError):
            pass
    hw_defaults = omlx.compute_hardware_serve_defaults()
    if ram_gb is None:
        ram_gb = float(hw_defaults["physical_gb"])
    recommendation = profiles.recommend_for_ram(ram_gb)
    return {
        "system": system,
        "mac_version": platform.mac_ver()[0] if system == "Darwin" else None,
        "arch": arch,
        "apple_silicon": (system, arch) == ("Darwin", "arm64"),
        "chip": chip,
        "ram_gb": ram_gb,
        "serve_defaults": hw_defaults,
        "recommendation": recommendation,
    }


def _probe_tools() -> dict[str, dict[str, Any]]:
    checks = (
        ("xcode_metal", "Xcode Metal", ("xcrun", "metal", "--version")),
        ("uv", "uv", ("uv", "--version")),
        ("node", "Node.js", ("node", "--version")),
        ("cargo", "Cargo", ("cargo", "--version")),
    )
    out: dict[str, dict[str, Any]] = {}
    for key, label, cmd in checks:
        try:
            first = capture_command(*cmd).splitlines()[0]
            out[key] = {"label": label, "available": True, "version": first}
        except (IndexError, RuntimeError) as exc:
            out[key] = {"label": label, "available": False, "error": str(exc)}
    return out


def collect_report(
    manifest: Mapping[str, Any],
    *,
    base_url: str | None = None,
    check_updates: bool = False,
    update_timeout: float = 3.0,
    env: Mapping[str, str] | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
    binary_finder: Callable[[str], str | None] | None = None,
    version_reader: Callable[[str | None], str | None] | None = None,
    health_probe: Callable[[str], dict[str, Any] | None] | None = None,
) -> dict[str, Any]:
    """Collect a structured diagnostic snapshot covering hardware, oMLX, models, harnesses, and issues."""
    hardware = _probe_hardware()
    tools = _probe_tools()

    base_path = omlx.resolve_base_path(env)
    resolved_url = (base_url or omlx.resolve_base_url(base_path=base_path, env=env)).rstrip("/").removesuffix("/v1")
    settings = omlx.read_settings(base_path)
    auth = settings.get("auth") if isinstance(settings.get("auth"), dict) else {}
    api_key_configured = isinstance(auth.get("api_key"), str) and bool(auth["api_key"].strip())
    app = omlx.find_app()
    omlx_bin = omlx.find_binary(manifest, base_path=base_path, env=env)
    venv = omlx.venv_path(manifest)

    runtime_info: dict[str, Any] | None = None
    runtime_error: str | None = None
    py = venv / "bin" / "python"
    if py.is_file():
        try:
            runtime_info = probe_runtime(py)
        except (RuntimeError, ValueError) as exc:
            runtime_error = str(exc)

    model_dirs = omlx.resolve_model_dirs(base_path=base_path, env=env)
    drafts_dir = omlx.resolve_drafts_dir(base_path=base_path, env=env)

    pinned_models: list[dict[str, Any]] = []
    for entry in manifest.get("models", []):
        slug = entry["slug"]
        status = "missing"
        found_path: str | None = None
        for mdir in model_dirs:
            cand = mdir / slug
            s = snapshot_status(cand, entry)
            if s != "missing":
                status = s
                found_path = str(cand)
                break
        pinned_models.append({
            "slug": slug,
            "alias": omlx.SLUG_TO_ALIAS.get(slug, slug),
            "status": status,
            "path": found_path,
        })

    pinned_drafts: list[dict[str, Any]] = []
    for entry in manifest.get("drafts", []):
        slug = entry["slug"]
        cand = drafts_dir / slug
        status = snapshot_status(cand, entry)
        pinned_drafts.append({
            "slug": slug,
            "status": status,
            "path": str(cand) if status != "missing" else None,
        })

    probe = health_probe or (lambda u: omlx.probe_health(u, timeout=3.0))
    health = probe(resolved_url)
    discover = discover_fn or omlx.discover_models
    discovered = discover(resolved_url, manifest=dict(manifest))
    discovered_models = discovered.get("models") or []

    inspected = harnesses.inspect_clients(
        manifest,
        base_url=resolved_url,
        discover_fn=lambda *_a, **_kw: discovered,
        binary_finder=binary_finder,
        version_reader=version_reader,
    )
    clients_info = inspected.get("clients", {})
    updates_info = harnesses.check_updates(timeout=update_timeout, binary_finder=binary_finder, version_reader=version_reader) if check_updates else None

    issues: list[dict[str, Any]] = []

    if not hardware["apple_silicon"]:
        issues.append({
            "code": "unsupported_platform",
            "severity": "error",
            "summary": f"oMLX requires Apple Silicon macOS (detected {hardware['system']} {hardware['arch']}).",
            "fixable": False,
            "fix_command": None,
        })

    if app is None and omlx_bin is None:
        issues.append({
            "code": "omlx_missing",
            "severity": "error",
            "summary": "Neither oMLX.app nor an oMLX CLI binary was found.",
            "fixable": False,
            "fix_command": "alloy init --install-runtime",
        })

    if omlx.is_loopback_url(resolved_url) and not api_key_configured:
        issues.append({
            "code": "missing_api_key",
            "severity": "warning",
            "summary": f"No loopback API key configured in {base_path / 'settings.json'}.",
            "fixable": True,
            "fix_command": "alloy doctor --fix",
        })

    if not discovered_models:
        rec = hardware["recommendation"]["alias"]
        issues.append({
            "code": "no_models_present",
            "severity": "warning",
            "summary": "No local MLX chat models found in oMLX model directories.",
            "fixable": False,
            "fix_command": f"alloy model pull {rec}",
        })

    if health is None:
        issues.append({
            "code": "server_offline",
            "severity": "warning",
            "summary": f"oMLX server is not reachable at {resolved_url}.",
            "fixable": False,
            "fix_command": "alloy serve",
        })

    for h in harnesses.all_harnesses():
        cdata = clients_info.get(h.id, {})
        drift = cdata.get("catalog_drift") if isinstance(cdata.get("catalog_drift"), dict) else {}
        if h.supports_sync and cdata.get("configured"):
            ep = h.read_endpoint_state()
            same_endpoint = ep is not None and bool(ep.base_url) and (
                omlx.normalize_urls(ep.base_url)[0] == omlx.normalize_urls(resolved_url)[0]
            )
            if same_endpoint:
                if drift.get("auth_drift"):
                    issues.append({
                        "code": "harness_auth_drift",
                        "severity": "error",
                        "client": h.id,
                        "summary": f"{h.display_name} API key is out of sync with oMLX settings.json (401 risk).",
                        "fixable": True,
                        "fix_command": "alloy doctor --fix",
                    })
                elif drift.get("has_drift"):
                    issues.append({
                        "code": "harness_catalog_drift",
                        "severity": "warning",
                        "client": h.id,
                        "summary": f"{h.display_name} model catalog is out of sync with local oMLX models.",
                        "fixable": True,
                        "fix_command": "alloy doctor --fix",
                    })
        if h.supports_mcp and cdata.get("installed") and not cdata.get("mcp_registered"):
            issues.append({
                "code": "mcp_not_registered",
                "severity": "info",
                "client": h.id,
                "summary": f"Alloy MCP server is not registered in {h.display_name}.",
                "fixable": True,
                "fix_command": f"alloy mcp install {h.id}",
            })

    ok = not any(item["severity"] == "error" for item in issues)
    return {
        "ok": ok,
        "hardware": hardware,
        "tools": tools,
        "omlx": {
            "app": {"path": str(app.path), "version": app.version} if app else None,
            "base_path": str(base_path),
            "base_url": resolved_url,
            "binary": omlx_bin,
            "api_key_configured": api_key_configured,
            "venv": str(venv),
            "runtime": runtime_info,
            "runtime_error": runtime_error,
            "server_running": health is not None,
            "server_health": health,
            "model_dirs": [str(d) for d in model_dirs],
            "drafts_dir": str(drafts_dir),
        },
        "models": {
            "source": discovered.get("source"),
            "discovered_count": len(discovered_models),
            "discovered": [
                {"id": m.get("id"), "loaded": bool(m.get("loaded")), "context_window": m.get("context_window")}
                for m in discovered_models
            ],
            "pinned": pinned_models,
            "drafts": pinned_drafts,
        },
        "harnesses": clients_info,
        "updates": updates_info,
        "issues": issues,
    }


def apply_fixes(
    manifest: Mapping[str, Any],
    report: Mapping[str, Any],
    *,
    base_url: str | None = None,
    dry_run: bool = False,
    include_mcp: bool = False,
    env: Mapping[str, str] | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Safely auto-repair fixable issues found in a doctor report."""
    resolved_url = base_url or report["omlx"]["base_url"]
    base_path = Path(report["omlx"]["base_path"])
    issues = list(report.get("issues") or [])
    actions: list[dict[str, Any]] = []
    fixed_codes: list[str] = []

    if any(i["code"] == "missing_api_key" for i in issues):
        if not dry_run:
            host = omlx.connectable_host(omlx.urlparse(resolved_url).hostname)
            omlx.ensure_loopback_auth(base_path, host, dict(os.environ if env is None else env))
        actions.append({
            "action": "ensure_loopback_auth",
            "target": str(base_path / "settings.json"),
            "applied": not dry_run,
        })
        fixed_codes.append("missing_api_key")

    drifted_clients = sorted({
        str(i["client"])
        for i in issues
        if i["code"] in ("harness_auth_drift", "harness_catalog_drift") and i.get("client")
    })
    if "missing_api_key" in fixed_codes:
        target_root = omlx.normalize_urls(resolved_url)[0]
        for h in harnesses.all_harnesses():
            if not (h.supports_sync and h.is_configured()) or h.id in drifted_clients:
                continue
            ep = h.read_endpoint_state()
            if ep is not None and ep.base_url and omlx.normalize_urls(ep.base_url)[0] == target_root:
                drifted_clients.append(h.id)
        drifted_clients.sort()
    if drifted_clients:
        sync_res = harnesses.sync_harnesses(
            manifest,
            clients=drifted_clients,
            base_url=resolved_url,
            dry_run=dry_run,
            discover_fn=discover_fn,
        )
        actions.append({
            "action": "sync_harnesses",
            "clients": drifted_clients,
            "applied": not dry_run,
            "preview_hash": sync_res.get("preview_hash"),
            "writes": sync_res.get("writes", []),
        })
        fixed_codes.extend(i["code"] for i in issues if i["code"] in ("harness_auth_drift", "harness_catalog_drift"))

    if include_mcp:
        mcp_clients = sorted({
            str(i["client"])
            for i in issues
            if i["code"] == "mcp_not_registered" and i.get("client")
        })
        if mcp_clients:
            mcp_res = harnesses.configure_mcp_many(
                clients=mcp_clients,
                base_url=resolved_url,
                dry_run=dry_run,
            )
            actions.append({
                "action": "configure_mcp",
                "clients": mcp_clients,
                "applied": not dry_run,
                "preview_hash": mcp_res.get("preview_hash"),
                "writes": mcp_res.get("writes", []),
            })
            fixed_codes.append("mcp_not_registered")

    return {
        "dry_run": dry_run,
        "actions": actions,
        "fixed_count": len(actions),
        "fixed_codes": sorted(set(fixed_codes)),
        "unfixable_issues": [i for i in issues if not i.get("fixable")],
    }


def format_report(report: Mapping[str, Any]) -> str:
    """Format a structured doctor report for clean terminal output."""
    lines: list[str] = []
    hw = report["hardware"]
    plat = f"{hw['system']} {hw['mac_version']} ({hw['arch']})" if hw.get("mac_version") else f"{hw['system']} ({hw['arch']})"
    lines.append(f"Platform: {plat}")
    if hw.get("chip"):
        rec = hw["recommendation"]
        lines.append(f"Hardware: {hw['chip']}, {hw['ram_gb']:g} GiB RAM (recommended: {rec['alias']} / {rec['model_profile']})")

    for item in report["tools"].values():
        if item.get("available"):
            lines.append(f"{item['label']}: {item['version']}")
        else:
            lines.append(f"{item['label']}: unavailable ({item.get('error', 'missing')})")

    ox = report["omlx"]
    if app := ox.get("app"):
        lines.append(f"oMLX.app: {app['path']}" + (f" (v{app['version']})" if app.get("version") else ""))
    else:
        lines.append("oMLX.app: not installed (optional macOS GUI: https://github.com/jundot/omlx/releases)")
    lines.append(f"oMLX data root: {ox['base_path']} (API key: {'configured' if ox['api_key_configured'] else 'none'})")

    if rt := ox.get("runtime"):
        kernels = rt.get("kernels") or {}
        ok_k = sum(bool(v.get("available")) for v in kernels.values())
        lines.append(f"oMLX {rt['omlx']} ({rt['revision']}), MLX {rt['mlx']}, kernels {ok_k}/{len(kernels)}")
    elif ox.get("binary"):
        lines.append(f"oMLX binary: {ox['binary']}")
    else:
        lines.append(f"oMLX runtime ({ox['venv']}): unavailable")

    for entry in report["models"]["pinned"]:
        label = {"pinned": "pinned snapshot downloaded", "present_unverified": "present (pin unverified)"}.get(entry["status"], "missing")
        lines.append(f"  model {entry['slug']}: {label}")
    for entry in report["models"]["drafts"]:
        label = {"pinned": "pinned snapshot downloaded", "present_unverified": "present (pin unverified)"}.get(entry["status"], "missing")
        lines.append(f"  draft {entry['slug']}: {label}")

    if health := ox.get("server_health"):
        pool = health.get("engine_pool") if isinstance(health.get("engine_pool"), dict) else {}
        parts = [f"pid={health['pid']}"] if health.get("pid") else []
        if "loaded_count" in pool and "model_count" in pool:
            parts.append(f"loaded={pool['loaded_count']}/{pool['model_count']}")
        suffix = f" ({', '.join(parts)})" if parts else ""
        lines.append(f"Server at {ox['base_url']}: {health.get('status', 'ok')}{suffix}")
    else:
        lines.append(f"Server at {ox['base_url']}: unavailable")

    for h in harnesses.all_harnesses():
        cdata = report["harnesses"].get(h.id, {})
        bits: list[str] = []
        ver = cdata.get("version")
        if ver:
            bits.append(f"v{ver}" if str(ver)[0].isdigit() else str(ver))
        else:
            bits.append("installed" if cdata.get("installed") else "not installed")
        if h.supports_sync and cdata.get("configured"):
            drift = cdata.get("catalog_drift") or {}
            if drift.get("auth_drift"):
                bits.append("API key drift (401 risk)")
            elif drift.get("has_drift"):
                bits.append("catalog drift")
            else:
                bits.append("synced")
        if h.supports_mcp:
            bits.append("MCP ok" if cdata.get("mcp_registered") else "MCP not registered")
        lines.append(f"Harness {h.id}: {', '.join(bits)}")

    actionable = [i for i in report["issues"] if i["severity"] in ("error", "warning")]
    if actionable:
        lines.append("Issues:")
        for item in actionable:
            hint = f" -> {item['fix_command']}" if item.get("fix_command") else ""
            lines.append(f"  [{item['severity']}] {item['summary']}{hint}")
    return "\n".join(lines)
