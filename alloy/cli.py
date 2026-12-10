"""Run local Apple Silicon MLX coding models via oMLX across Pi, Codex, OpenCode, and Claude Code."""

from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import platform
import socket
import subprocess
import sys
from urllib.parse import urlparse

from alloy import harnesses, omlx
from alloy.omlx import (
    ALIASES,
    ALLOY_KEY_PREFIX as _ALLOY_KEY_PREFIX,
    ROOT,
    STARTER,
    ensure_loopback_auth as _ensure_loopback_admin_auth,
    is_loopback_host as _is_loopback_host,
    resolve_api_key as resolve_local_api_key,
)
from alloy.plan import read_json as _read_json

RUNTIME_PROBE = (
    "from importlib.metadata import distribution, version; import json, mlx.core as mlx; "
    "from omlx.custom_kernels import native_kernel_status; p=distribution('omlx'); "
    "src=json.loads(p.read_text('direct_url.json') or '{}'); "
    "print(json.dumps({'omlx': p.version, 'revision': src.get('vcs_info', {}).get('commit_id'), "
    "'mlx': mlx.__version__, 'kernels': native_kernel_status(), "
    "'xgrammar': version('xgrammar'), 'tiktoken': version('tiktoken')}))"
)


def _exec_script(script: str, *args: str, python: str | None = None, **env: str) -> None:
    path = str(ROOT / "scripts" / script)
    command = [python, path, *args] if python else [path, *args]
    os.execvpe(command[0], command, os.environ | env)


def _capture(*command: str) -> str:
    try:
        res = subprocess.run(
            command, capture_output=True, text=True, timeout=15,
            env=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"}, check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise RuntimeError((exc.stderr or exc.stdout or "").strip() or str(exc)) from exc
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(str(exc)) from exc
    return (res.stdout or res.stderr).strip()


def _runtime_info(python: Path) -> dict:
    return json.loads(_capture(str(python), "-c", RUNTIME_PROBE))


def _runtime_matches(info: dict, runtime: dict) -> bool:
    kernels = info["kernels"]
    return (
        info["revision"] == runtime["revision"]
        and info["mlx"] == runtime["mlx"]
        and bool(kernels)
        and all(item["available"] for item in kernels.values())
    )


def _snapshot_status(target: Path, entry: dict) -> str:
    if not (target / "config.json").is_file():
        return "missing"
    marker = None
    for marker_name in (".alloy-snapshot.json", ".codex-mlx-bench-snapshot.json"):
        try:
            marker = _read_json(target / marker_name)
            break
        except (OSError, ValueError):
            continue
    expected = {k: entry[k] for k in ("repo", "revision")}
    return "pinned snapshot downloaded" if marker == expected else "present (pin unverified)"


def _reconcile_harnesses_safely(manifest: dict, base_url: str, *, env: dict[str, str] | None = None) -> list[str]:
    try:
        return harnesses.reconcile_loopback_auth(manifest, base_url, env=env)
    except Exception as exc:
        print(f"Warning: could not auto-sync oMLX API key to harnesses: {exc}", file=sys.stderr)
        return []


def _doctor(args: argparse.Namespace) -> None:
    system, arch = platform.system(), platform.machine()
    print(f"Platform: {system} {platform.mac_ver()[0]} ({arch})" if system == "Darwin" else f"Platform: {system} ({arch})")
    if (system, arch) == ("Darwin", "arm64"):
        chip, mem = _capture("sysctl", "-n", "machdep.cpu.brand_string", "hw.memsize").splitlines()
        print(f"Hardware: {chip}, {int(mem) / 2**30:g} GiB RAM")
    for label, cmd in (
        ("Xcode Metal", ("xcrun", "metal", "--version")),
        ("Codex CLI", ("codex", "--version")),
        ("Pi CLI", ("pi", "--version")),
        ("uv", ("uv", "--version")),
        ("Node.js", ("node", "--version")),
        ("Cargo", ("cargo", "--version")),
    ):
        try:
            print(f"{label}: {_capture(*cmd).splitlines()[0]}")
        except (IndexError, RuntimeError) as exc:
            print(f"{label}: unavailable ({exc})")

    base_path = omlx.resolve_base_path()
    settings = omlx.read_settings(base_path)
    auth = settings.get("auth") if isinstance(settings.get("auth"), dict) else {}
    has_key = isinstance(auth.get("api_key"), str) and bool(auth["api_key"].strip())
    if app := omlx.find_app():
        print(f"oMLX.app: {app.path}" + (f" (v{app.version})" if app.version else ""))
    else:
        print("oMLX.app: not installed (optional macOS GUI: https://github.com/jundot/omlx/releases)")
    print(f"oMLX data root: {base_path} (API key: {'configured' if has_key else 'none'})")

    venv = omlx.venv_path(args.manifest)
    try:
        info = _runtime_info(venv / "bin" / "python")
        ok = sum(v["available"] for v in info["kernels"].values())
        print(f"oMLX {info['omlx']} ({info['revision']}), MLX {info['mlx']}, kernels {ok}/{len(info['kernels'])}")
    except (RuntimeError, ValueError) as exc:
        print(f"oMLX runtime ({venv}): unavailable ({exc})")

    model_dirs = omlx.resolve_model_dirs(base_path=base_path)
    drafts_dir = omlx.resolve_drafts_dir(base_path=base_path)
    for entry in args.manifest["models"]:
        status = next(
            (s for mdir in model_dirs if (s := _snapshot_status(mdir / entry["slug"], entry)) != "missing"),
            "missing",
        )
        print(f"  model {entry['slug']}: {status}")
    for entry in args.manifest.get("drafts", []):
        print(f"  draft {entry['slug']}: {_snapshot_status(drafts_dir / entry['slug'], entry)}")

    base_url = args.base_url.rstrip("/").removesuffix("/v1")
    if (health := omlx.probe_health(base_url, timeout=3.0)) is not None:
        pool = health.get("engine_pool") if isinstance(health.get("engine_pool"), dict) else {}
        parts = [f"pid={health['pid']}"] if health.get("pid") else []
        if "loaded_count" in pool and "model_count" in pool:
            parts.append(f"loaded={pool['loaded_count']}/{pool['model_count']}")
        suffix = f" ({', '.join(parts)})" if parts else ""
        print(f"Server at {base_url}: {health.get('status', 'ok')}{suffix}")
    else:
        print(f"Server at {base_url}: unavailable")

    inspected = harnesses.inspect_clients(
        args.manifest,
        base_url=base_url,
        only_clients=[h.id for h in harnesses.all_harnesses() if h.supports_sync],
    )
    for h in harnesses.all_harnesses():
        if not h.supports_sync or not h.is_configured():
            continue
        cdata = inspected["clients"].get(h.id, {})
        drift = cdata.get("catalog_drift") if isinstance(cdata.get("catalog_drift"), dict) else {}
        if drift.get("auth_drift"):
            print(f"Harness {h.id}: API key out of sync (401 risk — run `alloy sync`)")
        elif drift.get("has_drift"):
            print(f"Harness {h.id}: model catalog drift (run `alloy sync`)")
        else:
            print(f"Harness {h.id}: synced")


def _setup(args: argparse.Namespace) -> None:
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise RuntimeError("oMLX requires macOS on Apple silicon.")
    runtime = args.manifest["runtime"]
    venv = omlx.venv_path(args.manifest)
    python = venv / "bin" / "python"
    ready = False
    if python.is_file():
        try:
            ready = _runtime_matches(_runtime_info(python), runtime) and (venv / "bin" / "omlx").is_file()
        except (RuntimeError, ValueError):
            pass
    if not ready:
        _capture("xcrun", "metal", "--version")
        if not python.is_file():
            subprocess.run(["uv", "venv", "--seed", "--python", runtime["python"], str(venv)], check=True)
        source = f"omlx @ git+https://github.com/{runtime['repo']}.git@{runtime['revision']}"
        subprocess.run([
            "uv", "pip", "install", "--python", str(python), "--no-cache", "--reinstall-package", "omlx",
            source, f"mlx=={runtime['mlx']}", "xgrammar", "tiktoken",
        ], check=True, env=os.environ | runtime["build_env"])
        info = _runtime_info(python)
        if not _runtime_matches(info, runtime) or not (venv / "bin" / "omlx").is_file():
            raise RuntimeError(f"Pinned oMLX runtime verification failed: {info}")
    print(f"Verified oMLX {runtime['revision']} and native Metal kernels in {venv}", flush=True)
    if not args.no_download:
        _download(args)


def _download(args: argparse.Namespace) -> None:
    base_path = omlx.resolve_base_path()
    model_dir = omlx.resolve_model_dirs(base_path=base_path)[0]
    drafts_dir = omlx.resolve_drafts_dir(base_path=base_path)
    models = [] if args.all else list(dict.fromkeys(args.models or [STARTER]))
    _exec_script(
        "download.sh",
        *models,
        OMLX_PYTHON=sys.executable,
        OMLX_BASE_PATH=str(base_path),
        OMLX_MODEL_DIR=str(model_dir),
        OMLX_DRAFT_DIR=str(drafts_dir),
    )


def _serve(args: argparse.Namespace) -> None:
    base_path = omlx.resolve_base_path()
    settings = omlx.read_settings(base_path)
    server_cfg = settings.get("server") if isinstance(settings.get("server"), dict) else {}
    cache_cfg = settings.get("cache") if isinstance(settings.get("cache"), dict) else {}

    host = args.host or (os.getenv("OMLX_HOST") or "").strip() or str(server_cfg.get("host") or "127.0.0.1")
    port = args.port
    if port is None:
        raw_port = (os.getenv("OMLX_PORT") or "").strip() or server_cfg.get("port") or 8000
        port = _port(str(raw_port))
    connect_host = omlx.connectable_host(host)
    connect_url = omlx.format_http_url(connect_host, port)

    try:
        conn = socket.create_connection((connect_host, port), timeout=0.5)
    except ConnectionRefusedError:
        pass
    else:
        conn.close()
        health = omlx.probe_health(connect_url)
        if health is not None and not (args.apply_profile or args.profile is not None):
            synced = _reconcile_harnesses_safely(args.manifest, connect_url)
            pool = health.get("engine_pool") if isinstance(health.get("engine_pool"), dict) else {}
            details = [f"PID {health['pid']}"] if health.get("pid") else []
            if "loaded_count" in pool and "model_count" in pool:
                details.append(f"{pool['loaded_count']}/{pool['model_count']} models loaded")
            suffix = f" ({', '.join(details)})" if details else ""
            print(f"oMLX is already running at {connect_url}{suffix}.")
            if synced:
                print(f"Synced oMLX API key to: {', '.join(synced)}")
            return
        raise RuntimeError(f"Port {port} is already in use.")

    if args.apply_profile or args.profile is not None:
        profile = args.profile or "codex-64gb"
        model_dir = str(omlx.resolve_model_dirs(base_path=base_path)[0])
        cache_default = str(cache_cfg.get("ssd_cache_dir") or (base_path / "cache"))
        cache_dir = str(Path(os.getenv("OMLX_CACHE_DIR", cache_default)).expanduser())
        env = {
            "OMLX_BASE_PATH": str(base_path),
            "OMLX_PORT": str(port),
            "OMLX_MODEL_DIR": model_dir,
            "OMLX_CACHE_DIR": cache_dir,
        }
        if args.memory_guard_gb is not None:
            env["OMLX_MEMORY_GUARD_GB"] = str(args.memory_guard_gb)
        _exec_script("serve.sh", profile, **env)
        return

    omlx_bin = omlx.find_binary(args.manifest, base_path=base_path)
    if not omlx_bin:
        raise RuntimeError("oMLX binary not found. Run 'alloy setup --no-download' or install oMLX.app first.")

    hw = omlx.compute_hardware_serve_defaults()
    guard_gb = args.memory_guard_gb if args.memory_guard_gb is not None else hw["auto_guard_gb"]
    guard_str = str(int(guard_gb)) if float(guard_gb).is_integer() else f"{guard_gb:g}"
    model_dir = str(omlx.resolve_model_dirs(base_path=base_path)[0])
    cache_default = str(cache_cfg.get("ssd_cache_dir") or (base_path / "cache"))
    cache_dir = str(Path(os.getenv("OMLX_CACHE_DIR", cache_default)).expanduser())

    env = os.environ | {
        "OMLX_CACHE_ENABLED": "true",
        "OMLX_HOT_CACHE_ONLY": "false",
        "OMLX_HOT_CACHE_WRITE_THROUGH": "true",
        "OMLX_MARKITDOWN_ENABLED": "false",
        "OMLX_DECODE_BURST_MAX_STEPS": os.getenv("OMLX_DECODE_BURST_MAX_STEPS", "64"),
        "OMLX_DECODE_BURST_BUDGET_SINGLE_S": os.getenv("OMLX_DECODE_BURST_BUDGET_SINGLE_S", "0.2"),
    }
    cmd = [
        omlx_bin,
        "serve",
        "--base-path", str(base_path),
        "--host", host,
        "--port", str(port),
        "--model-dir", model_dir,
        "--paged-ssd-cache-dir", cache_dir,
        "--no-hf-cache",
        "--memory-guard-gb", guard_str,
        "--hot-cache-max-size", hw["hot_cache_max_size"],
        "--hot-cache-write-through",
        "--paged-ssd-cache-max-size", hw["ssd_cache_max_size"],
        "--max-concurrent-requests", "4",
        "--sse-keepalive-mode", "chunk",
    ]
    omlx.ensure_loopback_auth(base_path, host, env)
    if synced := _reconcile_harnesses_safely(args.manifest, connect_url, env=env):
        print(f"Synced oMLX API key to: {', '.join(synced)}", flush=True)
    os.execvpe(cmd[0], cmd, env)


def _parse_kv_value(raw: str) -> object:
    low = raw.lower()
    if low == "true":
        return True
    if low == "false":
        return False
    if low in ("null", "none"):
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return raw


def _model_cmd(args: argparse.Namespace) -> None:
    from alloy.mcp_server import _call_tool as _mcp_call_tool

    os.environ["OMLX_BASE_URL"] = args.base_url
    model_id = ALIASES.get(args.model, args.model)
    if args.model_action == "settings":
        print(json.dumps(_mcp_call_tool("alloy_get_model_settings", {"model_id": model_id}), indent=2, ensure_ascii=False))
        return
    if args.model_action == "tune":
        patch: dict[str, object] = {}
        for item in args.set_pairs or []:
            if "=" not in item:
                raise ValueError(f"Expected KEY=VALUE for --set, got {item!r}")
            k, v = item.split("=", 1)
            patch[k.strip()] = _parse_kv_value(v.strip())
        if not patch:
            raise ValueError("Provide at least one --set KEY=VALUE pair.")
        out = _mcp_call_tool("alloy_update_model_settings", {
            "model_id": model_id, "settings": patch, "reload": bool(args.reload),
        })
        print(json.dumps(out, indent=2, ensure_ascii=False))
        return
    raise ValueError(f"Unknown model action: {args.model_action}")


def _speed_check_cmd(args: argparse.Namespace) -> None:
    from alloy.mcp_server import _call_tool as _mcp_call_tool

    os.environ["OMLX_BASE_URL"] = args.base_url
    model_id = ALIASES.get(args.model, args.model)
    out = _mcp_call_tool("alloy_speed_check", {
        "model_id": model_id, "prompt_tokens": args.prompt_tokens, "max_tokens": args.max_tokens,
    })
    print(json.dumps(out, indent=2, ensure_ascii=False))


def _sync_cmd(args: argparse.Namespace) -> None:
    res = harnesses.sync_harnesses(
        args.manifest,
        clients=args.clients or None,
        base_url=args.base_url,
        dry_run=args.dry_run,
        expected_hash=args.expected_hash,
    )
    if args.json:
        print(json.dumps(res, indent=2, ensure_ascii=False))
        return
    action = "Would sync" if args.dry_run else "Synced"
    clients_str = ", ".join(res["synced_clients"]) or "no configured harnesses"
    print(f"{action} {len(res['discovered_models'])} local model(s) ({res['source']}) -> {clients_str}")
    for w in res["warnings"]:
        print(f"Warning: {w}", file=sys.stderr)


def _configure(args: argparse.Namespace) -> None:
    models = [part for model in args.model or () for part in ("--model", model)]
    _exec_script("configure-models.py", "--base-url", args.base_url,
                 "--model-profile", args.model_profile, *models, python=sys.executable)


def _codex(args: argparse.Namespace) -> None:
    parsed = urlparse(omlx.resolve_base_url())
    env: dict[str, str] = {}
    if not os.getenv("OMLX_HOST") and parsed.hostname:
        env["OMLX_HOST"] = parsed.hostname
    if not os.getenv("OMLX_PORT") and parsed.port:
        env["OMLX_PORT"] = str(parsed.port)
    _exec_script("codex-launch.sh", args.model, "--", *args.codex_args, **env)


def _pi(args: argparse.Namespace) -> None:
    res = harnesses.configure_harness(
        args.manifest,
        client="pi",
        model=args.model,
        thinking=args.thinking,
        base_url=args.base_url,
        dry_run=False,
    )
    print(f"Configured Pi at {res['agent_dir']} (default: omlx/{args.model}, thinking: {args.thinking})")
    if args.launch:
        os.execvpe("pi", ["pi", "--model", f"omlx/{args.model}", "--thinking", args.thinking, *args.pi_args], os.environ)


def _bench(args: argparse.Namespace) -> None:
    runtime_python = omlx.venv_path(args.manifest) / "bin" / "python"
    python = str(runtime_python) if os.access(runtime_python, os.X_OK) else sys.executable
    options = [
        args.mode, "--track", args.track, "--base-url", args.base_url, "--thinking", args.thinking,
        "--codex-launcher", args.codex_launcher, "--codex-timeout", str(args.codex_timeout),
        "--codex-max-turns", str(args.codex_max_turns),
    ]
    if args.max_tokens is not None:
        options += ["--max-tokens", str(args.max_tokens)]
    if args.models:
        options += ["--models", *(ALIASES.get(m, m) for m in args.models)]
    _exec_script("benchmark.py", *options, python=python)


def _port(value: str) -> int:
    port = int(value)
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("port must be between 1 and 65535")
    return port


def _memory(value: str) -> float:
    memory = float(value)
    if not math.isfinite(memory) or memory <= 0:
        raise argparse.ArgumentTypeError("memory guard must be a positive number of GB")
    return memory


def _parser(manifest: dict) -> argparse.ArgumentParser:
    from alloy.mcp_server import run_mcp_stdio
    from alloy.studio import add_studio_subparser

    pinned = {entry["slug"] for entry in manifest["models"]}
    default_base_url = omlx.resolve_base_url()

    def model(value: str) -> str:
        slug = ALIASES.get(value, value)
        if slug not in pinned:
            raise argparse.ArgumentTypeError(f"unknown model {value!r} (aliases: {', '.join(ALIASES)})")
        return slug

    parser = argparse.ArgumentParser(prog="alloy", description=__doc__, epilog=f"Model aliases: {', '.join(ALIASES)}")
    commands = parser.add_subparsers(dest="command", required=True)

    doctor = commands.add_parser("doctor", help="Check hardware, oMLX kernels, models, server health, and harness drift")
    doctor.add_argument("--base-url", default=default_base_url)
    doctor.set_defaults(run=_doctor)

    setup = commands.add_parser("setup", help="Install pinned oMLX and download starter model + DFlash2 draft")
    selected = setup.add_mutually_exclusive_group()
    selected.add_argument("--models", nargs="+", action="extend", type=model, metavar="MODEL")
    selected.add_argument("--all", action="store_true", help="Download all pinned models and drafts")
    selected.add_argument("--no-download", action="store_true", help="Install the runtime only")
    setup.set_defaults(run=_setup)

    download = commands.add_parser("download", help="Download pinned model snapshots and matching DFlash2 drafts")
    selected = download.add_mutually_exclusive_group()
    selected.add_argument("--model", dest="models", action="append", type=model, metavar="MODEL")
    selected.add_argument("--all", action="store_true", help="Download all pinned models and drafts")
    download.set_defaults(run=_download)

    serve = commands.add_parser("serve", help="Start oMLX cleanly with auto RAM guard (pass --profile for benchmark presets)")
    serve.add_argument("--profile", choices=("codex-64gb", "codex-36gb", "bench-nocache", "bench-ssd-only"), default=None)
    serve.add_argument("--apply-profile", action="store_true", help="Apply offline benchmark profile via scripts/serve.sh before starting")
    serve.add_argument("--host", default=None)
    serve.add_argument("--port", type=_port, default=None)
    serve.add_argument("--memory-guard-gb", type=_memory, default=os.getenv("OMLX_MEMORY_GUARD_GB"))
    serve.set_defaults(run=_serve)

    configure = commands.add_parser("configure", help="Apply 64gb or 36gb model settings to running oMLX")
    configure.add_argument("--model", action="append", type=model, metavar="MODEL")
    configure.add_argument("--model-profile", choices=("64gb", "36gb"), default="64gb")
    configure.add_argument("--base-url", default=default_base_url)
    configure.set_defaults(run=_configure)

    model_parser = commands.add_parser("model", help="Inspect or tune any local model's oMLX settings")
    model_sub = model_parser.add_subparsers(dest="model_action", required=True)
    m_settings = model_sub.add_parser("settings", help="Print a model's live oMLX settings and capabilities as JSON")
    m_settings.add_argument("model", metavar="MODEL")
    m_settings.add_argument("--base-url", default=default_base_url)
    m_settings.set_defaults(run=_model_cmd)
    m_tune = model_sub.add_parser("tune", help="Patch a model's oMLX settings (e.g. --set temperature=0.8 --set dflash_block_size=6)")
    m_tune.add_argument("model", metavar="MODEL")
    m_tune.add_argument("--set", dest="set_pairs", action="append", required=True, metavar="KEY=VALUE")
    m_tune.add_argument("--reload", action="store_true", help="Unload and reload the model if currently loaded")
    m_tune.add_argument("--base-url", default=default_base_url)
    m_tune.set_defaults(run=_model_cmd)

    speed_check = commands.add_parser("speed-check", help="Run a deterministic prefill + decode throughput check on a local model")
    speed_check.add_argument("model", metavar="MODEL")
    speed_check.add_argument("--prompt-tokens", type=int, default=1024)
    speed_check.add_argument("--max-tokens", type=int, default=128)
    speed_check.add_argument("--base-url", default=default_base_url)
    speed_check.set_defaults(run=_speed_check_cmd)

    sync = commands.add_parser("sync", help="Sync live local models across connected harnesses (Pi, OpenCode, Codex profile)")
    sync.add_argument("--clients", nargs="*", choices=("pi", "opencode", "codex-profile"), default=None)
    sync.add_argument("--base-url", default=default_base_url)
    sync.add_argument("--dry-run", action="store_true")
    sync.add_argument("--expected-hash", help="Require the configuration and catalog from this preview hash.")
    sync.add_argument("--json", action="store_true")
    sync.set_defaults(run=_sync_cmd)

    codex = commands.add_parser("codex", help="Launch Codex CLI against a local model")
    codex.add_argument("model", type=model, metavar="MODEL")
    codex.add_argument("codex_args", nargs=argparse.REMAINDER, metavar="-- CODEX_ARGS")
    codex.set_defaults(run=_codex)

    pi = commands.add_parser("pi", help="Configure local Pi for oMLX models")
    pi.add_argument("--model", type=lambda v: ALIASES.get(v, v), default=STARTER, metavar="MODEL")
    pi.add_argument("--thinking", choices=("off", "minimal", "low", "medium", "high", "xhigh"), default="high")
    pi.add_argument("--base-url", default=default_base_url)
    pi.add_argument("--launch", action="store_true", help="Launch interactive Pi after writing config")
    pi.add_argument("pi_args", nargs=argparse.REMAINDER, metavar="-- PI_ARGS")
    pi.set_defaults(run=_pi)

    bench = commands.add_parser("bench", help="Benchmark serving, coding, and Codex")
    mode = bench.add_mutually_exclusive_group()
    mode.add_argument("--quick", dest="mode", action="store_const", const="--quick", default="--quick")
    mode.add_argument("--full", dest="mode", action="store_const", const="--full")
    bench.add_argument("--track", choices=("serving", "coding", "codex", "all"), default="all")
    bench.add_argument("--models", nargs="+", action="extend", metavar="MODEL")
    bench.add_argument("--base-url", default=default_base_url)
    bench.add_argument("--thinking", choices=("off", "on"), default="off")
    bench.add_argument("--max-tokens", type=int)
    bench.add_argument("--codex-launcher", choices=("direct", "omlx"), default="omlx")
    bench.add_argument("--codex-timeout", type=float, default=180)
    bench.add_argument("--codex-max-turns", type=int, default=12)
    bench.set_defaults(run=_bench)

    mcp = commands.add_parser("mcp", help="Run the Alloy stdio MCP server so AI harnesses can control local MLX models")
    mcp.set_defaults(run=lambda _a: run_mcp_stdio())

    add_studio_subparser(commands, manifest)
    return parser


def main(argv: list[str] | None = None) -> int:
    manifest = _read_json(ROOT / "locks" / "manifest.json")
    parser = _parser(manifest)
    args = parser.parse_args(argv)
    args.manifest = manifest
    try:
        args.run(args)
    except (OSError, RuntimeError, subprocess.CalledProcessError, ValueError) as exc:
        parser.exit(1, f"alloy: {exc}\n")
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
