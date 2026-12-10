"""One-command hardware-aware onboarding (`alloy init`) and smart model selection (`alloy run`)."""

from __future__ import annotations

from collections.abc import Callable, Mapping, Sequence
import os
from pathlib import Path
import platform
import subprocess
import sys
from typing import Any

from alloy import diagnostics, harnesses, omlx, profiles, skill
from alloy.plan import ConfigurationPreviewChanged


def ensure_pinned_runtime(manifest: Mapping[str, Any]) -> dict[str, Any]:
    """Verify or install the pinned oMLX runtime venv with native Metal kernels."""
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise RuntimeError("oMLX requires macOS on Apple silicon.")
    runtime = manifest["runtime"]
    venv = omlx.venv_path(manifest)
    python = venv / "bin" / "python"
    ready = False
    if python.is_file():
        try:
            ready = diagnostics.runtime_matches(diagnostics.probe_runtime(python), runtime) and (venv / "bin" / "omlx").is_file()
        except (RuntimeError, ValueError):
            pass
    if not ready:
        diagnostics.capture_command("xcrun", "metal", "--version")
        if not python.is_file():
            subprocess.run(
                ["uv", "venv", "--seed", "--python", runtime["python"], str(venv)],
                stdout=sys.stderr,
                check=True,
            )
        source = f"omlx @ git+https://github.com/{runtime['repo']}.git@{runtime['revision']}"
        subprocess.run(
            [
                "uv", "pip", "install", "--python", str(python), "--no-cache", "--reinstall-package", "omlx",
                source, f"mlx=={runtime['mlx']}", "xgrammar", "tiktoken",
            ],
            stdout=sys.stderr,
            check=True,
            env=os.environ | runtime["build_env"],
        )
        info = diagnostics.probe_runtime(python)
        if not diagnostics.runtime_matches(info, runtime) or not (venv / "bin" / "omlx").is_file():
            raise RuntimeError(f"Pinned oMLX runtime verification failed: {info}")
    return {"venv": str(venv), "revision": runtime["revision"], "installed_now": not ready}


def choose_default_model(
    manifest: Mapping[str, Any],
    *,
    base_url: str | None = None,
    discovered: Mapping[str, Any] | None = None,
    ram_gb: float | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
) -> str:
    """Pick the best local model automatically: loaded -> hardware-recommended present -> first discovered -> recommended."""
    resolved_url = base_url or omlx.resolve_base_url()
    disc = dict(discovered) if discovered is not None else (discover_fn or omlx.discover_models)(resolved_url, manifest=dict(manifest))
    models = [m for m in disc.get("models") or [] if isinstance(m, Mapping) and m.get("id")]

    for entry in models:
        if entry.get("loaded"):
            return str(entry["id"])

    if ram_gb is None:
        ram_gb = float(omlx.compute_hardware_serve_defaults()["physical_gb"])
    rec_slug = profiles.recommend_for_ram(ram_gb)["model"]
    ids = [str(m["id"]) for m in models]
    if rec_slug in ids:
        return rec_slug
    if ids:
        return ids[0]
    return rec_slug


def run_init(
    manifest: Mapping[str, Any],
    *,
    base_url: str | None = None,
    clients: Sequence[str] | None = None,
    models: Sequence[str] | None = None,
    all_models: bool = False,
    download: bool = True,
    install_runtime: bool = False,
    configure_mcp: bool = True,
    install_skill_flag: bool = False,
    skill_targets: Sequence[str] | None = None,
    dry_run: bool = False,
    expected_hash: str | None = None,
    env: Mapping[str, str] | None = None,
    discover_fn: Callable[..., dict[str, Any]] | None = None,
    binary_finder: Callable[[str], str | None] | None = None,
    downloader: Callable[..., Any] | None = None,
    runtime_installer: Callable[[Mapping[str, Any]], dict[str, Any]] | None = None,
    health_probe: Callable[[str], dict[str, Any] | None] | None = None,
    ram_gb: float | None = None,
) -> dict[str, Any]:
    """One-command idempotent, hardware-aware onboarding for humans and AI coding agents."""
    hw_defaults = omlx.compute_hardware_serve_defaults()
    total_ram = float(hw_defaults["physical_gb"]) if ram_gb is None else float(ram_gb)
    recommendation = profiles.recommend_for_ram(total_ram)

    base_path = omlx.resolve_base_path(env)
    resolved_url = (base_url or omlx.resolve_base_url(base_path=base_path, env=env)).rstrip("/").removesuffix("/v1")
    omlx_app = omlx.find_app()
    omlx_bin = omlx.find_binary(manifest, base_path=base_path, env=env)

    # 1. Inspect existing auth, models, and harnesses BEFORE mutating anything
    auth_settings = omlx.read_settings(base_path).get("auth")
    has_key = isinstance(auth_settings, dict) and isinstance(auth_settings.get("api_key"), str) and bool(auth_settings["api_key"].strip())
    needs_auth_provision = omlx.is_loopback_url(resolved_url) and not has_key

    discover = discover_fn or omlx.discover_models
    pre_disc = discover(resolved_url, manifest=dict(manifest))
    pre_models = pre_disc.get("models") or []

    def _is_installed(h: harnesses.Harness) -> bool:
        return (binary_finder(h.id) if binary_finder else h.find_binary()) is not None

    detected_harnesses = [h.id for h in harnesses.all_harnesses() if _is_installed(h)]
    if clients is not None:
        sync_targets = [harnesses.get_harness(c).sync_id for c in clients if harnesses.get_harness(c).supports_sync]
    else:
        sync_targets = [
            h.sync_id for h in harnesses.all_harnesses()
            if h.supports_sync and (_is_installed(h) or h.is_configured())
        ]

    preferred_model = (
        omlx.ALIASES.get(models[0], models[0])
        if models
        else choose_default_model(manifest, base_url=resolved_url, discovered=pre_disc, ram_gb=total_ram, discover_fn=discover)
    )

    # Validate --expected-hash BEFORE any side effects (runtime install, auth provisioning, downloads).
    if expected_hash is not None and not dry_run and sync_targets:
        preflight = harnesses.sync_harnesses(
            manifest,
            clients=sync_targets,
            preferred_model=preferred_model,
            base_url=resolved_url,
            dry_run=True,
            discover_fn=lambda *_a, **_kw: pre_disc,
        )
        if preflight.get("preview_hash") != expected_hash:
            raise ConfigurationPreviewChanged()

    # 2. Runtime check / optional pinned install
    runtime_action: dict[str, Any]
    if install_runtime or (omlx_app is None and omlx_bin is None):
        if dry_run:
            runtime_action = {"status": "would_install_runtime", "venv": str(omlx.venv_path(manifest))}
        else:
            installer = runtime_installer or ensure_pinned_runtime
            runtime_action = {"status": "installed", **installer(manifest)}
            omlx_bin = omlx.find_binary(manifest, base_path=base_path, env=env)
    else:
        runtime_action = {
            "status": "reused",
            "app": str(omlx_app.path) if omlx_app else None,
            "binary": omlx_bin,
        }

    # 3. Loopback API key provisioning
    auth_action = "existing"
    if needs_auth_provision:
        if dry_run:
            auth_action = "would_provision"
        else:
            host = omlx.connectable_host(omlx.urlparse(resolved_url).hostname)
            omlx.ensure_loopback_auth(base_path, host, dict(os.environ if env is None else env))
            auth_action = "provisioned"

    # 4. Optionally download recommended / requested snapshots
    download_plan: dict[str, Any] = {"status": "skipped", "models": []}
    if download:
        if all_models:
            target_slugs = [m["slug"] for m in manifest.get("models", [])]
        elif models:
            target_slugs = list(dict.fromkeys(omlx.ALIASES.get(m, m) for m in models))
        elif not pre_models:
            target_slugs = [recommendation["model"]]
        else:
            target_slugs = []

        if target_slugs:
            if dry_run:
                download_plan = {"status": "would_download", "models": target_slugs}
            else:
                written = omlx.download_models(
                    manifest,
                    slugs=target_slugs,
                    base_path=base_path,
                    env=env,
                    downloader=downloader,
                )
                download_plan = {"status": "downloaded", "models": target_slugs, "paths": [str(p) for p in written]}
        elif pre_models:
            download_plan = {
                "status": "reused_existing",
                "models": [m.get("id") for m in pre_models if m.get("id")],
            }

    if not dry_run and download_plan["status"] == "downloaded" and not models:
        preferred_model = choose_default_model(manifest, base_url=resolved_url, ram_gb=total_ram, discover_fn=discover)

    # 5. Sync detected/selected harnesses.
    # If we just provisioned a fresh random key or downloaded new snapshots, expected_hash was already verified
    # against the pre-mutation preview above; pass expected_hash into locked commit when inputs didn't shift.
    commit_expected_hash = (
        expected_hash
        if (dry_run or (auth_action != "provisioned" and download_plan["status"] != "downloaded"))
        else None
    )
    sync_res = (
        harnesses.sync_harnesses(
            manifest,
            clients=sync_targets,
            preferred_model=preferred_model,
            base_url=resolved_url,
            dry_run=dry_run,
            expected_hash=commit_expected_hash,
            discover_fn=discover,
        )
        if sync_targets
        else {"dry_run": dry_run, "synced_clients": [], "writes": [], "warnings": []}
    )

    # 6. Optional MCP registration for detected MCP-capable harnesses
    mcp_res: dict[str, Any] | None = None
    if configure_mcp:
        mcp_targets = (
            [harnesses.get_harness(c).id for c in clients if harnesses.get_harness(c).supports_mcp]
            if clients is not None
            else [h.id for h in harnesses.all_harnesses() if h.supports_mcp and _is_installed(h)]
        )
        if mcp_targets:
            mcp_res = harnesses.configure_mcp_many(
                clients=mcp_targets,
                base_url=resolved_url,
                dry_run=dry_run,
                binary_finder=binary_finder,
            )

    # 6. Optional Agent Skill install
    skill_res: dict[str, Any] | None = None
    if install_skill_flag:
        skill_res = skill.install_skill(targets=skill_targets, dry_run=dry_run)

    # 7. Next steps
    probe = health_probe or (lambda u: omlx.probe_health(u, timeout=1.5))
    server_running = probe(resolved_url) is not None
    next_steps: list[str] = []
    if not server_running:
        next_steps.append("Open oMLX.app or run `alloy serve` to start the local server.")
    if "pi" in detected_harnesses:
        next_steps.append("Launch Pi with local MLX: `alloy run pi`")
    elif detected_harnesses:
        next_steps.append(f"Launch {detected_harnesses[0]} with local MLX: `alloy run {detected_harnesses[0]}`")
    else:
        next_steps.append("Install a harness (e.g. `npm install -g @earendil-works/pi-coding-agent`) then run `alloy sync --clients pi`.")
    next_steps.append("Inspect full health anytime: `alloy doctor` (or `alloy doctor --json`)")

    return {
        "dry_run": dry_run,
        "hardware": {"ram_gb": total_ram, "recommendation": recommendation},
        "omlx": {
            "base_path": str(base_path),
            "base_url": resolved_url,
            "server_running": server_running,
            "runtime": runtime_action,
            "auth": auth_action,
        },
        "download": download_plan,
        "detected_harnesses": detected_harnesses,
        "preferred_model": preferred_model,
        "sync": sync_res,
        "mcp": mcp_res,
        "skill": skill_res,
        "next_steps": next_steps,
    }
