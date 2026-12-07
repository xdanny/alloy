"""Run Codex and Pi against pinned local MLX models on Apple silicon via oMLX."""

from __future__ import annotations

import argparse
from collections.abc import Mapping
import fcntl
import json
import math
import os
from pathlib import Path
import platform
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from urllib.parse import urlparse
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
STARTER = "qwen4-35b-oq6e-mtp"
ALIASES = {
    "qwen4-6bit": "qwen4-35b-oq6e-mtp",
    "qwen4-5bit": "qwen4-35b-oq5e-mtp",
    "qwen4": "qwen4-35b-oq4e-mtp",
    "qwen4-unsloth": "qwen4-35b-unsloth-4bit",
    "qwen3.5": "qwen3.5-35b-optiq-4bit",
    "inkling": "inkling-2-mini-oq4e-mtp",
}
RUNTIME_PROBE = (
    "from importlib.metadata import distribution, version; import json, mlx.core as mlx; "
    "from omlx.custom_kernels import native_kernel_status; p=distribution('omlx'); "
    "src=json.loads(p.read_text('direct_url.json') or '{}'); "
    "print(json.dumps({'omlx': p.version, 'revision': src.get('vcs_info', {}).get('commit_id'), "
    "'mlx': mlx.__version__, 'kernels': native_kernel_status(), "
    "'xgrammar': version('xgrammar'), 'tiktoken': version('tiktoken')}))"
)


def _read_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def _venv(runtime: dict) -> Path:
    return Path(os.getenv("OMLX_VENV", runtime["venv"])).expanduser().resolve()


def _base_url() -> str:
    return os.getenv("OMLX_BASE_URL") or f"http://127.0.0.1:{os.getenv('OMLX_PORT') or '8000'}"


def _exec_script(script: str, *args: str, python: str | None = None, **env: str) -> None:
    path = str(ROOT / "scripts" / script)
    command = [python, path, *args] if python else [path, *args]
    os.execvpe(command[0], command, os.environ | env)


def _capture(*command: str) -> str:
    try:
        res = subprocess.run(command, capture_output=True, text=True, timeout=15,
                             env=os.environ | {"PYTHONDONTWRITEBYTECODE": "1"}, check=True)
    except subprocess.CalledProcessError as exc:
        raise RuntimeError((exc.stderr or exc.stdout or "").strip() or str(exc)) from exc
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(str(exc)) from exc
    return (res.stdout or res.stderr).strip()


def _runtime_info(python: Path) -> dict:
    return json.loads(_capture(str(python), "-c", RUNTIME_PROBE))


def _runtime_matches(info: dict, runtime: dict) -> bool:
    kernels = info["kernels"]
    return (info["revision"] == runtime["revision"] and info["mlx"] == runtime["mlx"]
            and bool(kernels) and all(item["available"] for item in kernels.values()))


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

    runtime = args.manifest["runtime"]
    venv = _venv(runtime)
    try:
        info = _runtime_info(venv / "bin" / "python")
        ok = sum(v["available"] for v in info["kernels"].values())
        print(f"oMLX {info['omlx']} ({info['revision']}), MLX {info['mlx']}, kernels {ok}/{len(info['kernels'])}")
    except (RuntimeError, ValueError) as exc:
        print(f"oMLX runtime ({venv}): unavailable ({exc})")

    models_dir = Path(os.getenv("OMLX_MODEL_DIR", "~/.omlx/models")).expanduser()
    drafts_dir = Path(os.getenv("OMLX_DRAFT_DIR", "~/.omlx/drafts")).expanduser()
    for entry in args.manifest["models"]:
        print(f"  model {entry['slug']}: {_snapshot_status(models_dir / entry['slug'], entry)}")
    for entry in args.manifest.get("drafts", []):
        print(f"  draft {entry['slug']}: {_snapshot_status(drafts_dir / entry['slug'], entry)}")

    base_url = args.base_url.rstrip("/").removesuffix("/v1")
    try:
        with urlopen(f"{base_url}/health", timeout=3) as response:
            print(f"Server at {base_url}: {json.load(response).get('status', 'ok')}")
    except (OSError, ValueError) as exc:
        print(f"Server at {base_url}: unavailable ({exc})")


def _setup(args: argparse.Namespace) -> None:
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise RuntimeError("oMLX requires macOS on Apple silicon.")
    runtime = args.manifest["runtime"]
    venv = _venv(runtime)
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
    models = [] if args.all else list(dict.fromkeys(args.models or [STARTER]))
    _exec_script("download.sh", *models, OMLX_PYTHON=sys.executable)


def _is_loopback_host(host: str) -> bool:
    return host.strip().lower() in ("127.0.0.1", "localhost", "::1")


_ALLOY_KEY_PREFIX = "alloy_"
_AUTO_LOOPBACK_AUTH_MARKER = ".alloy-auto-loopback-auth"


def _narrow_wildcard_cors(data: dict) -> bool:
    if data.get("server") is None:
        data["server"] = {"cors_origins": []}
        return True
    server = data["server"]
    if isinstance(server, dict) and server.get("cors_origins") == ["*"]:
        server["cors_origins"] = []
        return True
    return False


def _write_settings_atomic(settings_path: Path, data: dict[str, object], *, mode: int = 0o600) -> None:
    settings_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=settings_path.parent, prefix=".alloy-settings-") as tmp_dir:
        tmp_path = Path(tmp_dir) / settings_path.name
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.chmod(tmp_path, mode)
            json.dump(data, handle, indent=2)
            handle.write("\n")
        os.replace(tmp_path, settings_path)


def _ensure_loopback_admin_auth(base_path: str, host: str, env: dict[str, str]) -> str | None:
    """Provision an Alloy API key for an unconfigured loopback server and retire legacy bypasses."""
    base = Path(base_path).expanduser()
    is_loopback = _is_loopback_host(host)
    has_env_key = bool((env.get("OMLX_API_KEY") or "").strip())
    if not base.exists():
        if not is_loopback or has_env_key:
            return None
        base.mkdir(parents=True, exist_ok=True)

    # Alloy.app takes the same lock so concurrent starts agree on the key.
    fd = os.open(base, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return _ensure_loopback_admin_auth_locked(base, is_loopback and not has_env_key)
    finally:
        os.close(fd)


def _ensure_loopback_admin_auth_locked(base: Path, can_provision: bool) -> str | None:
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
        isinstance(configured_host, str) and bool(configured_host.strip()) and not _is_loopback_host(configured_host)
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
            key = _ALLOY_KEY_PREFIX + secrets.token_urlsafe(32)
            auth.update(api_key=key, skip_api_key_verification=False, allow_unauthenticated_inference=False)
            _narrow_wildcard_cors(data)
            if isinstance(data.get("server"), dict):
                data["server"].setdefault("cors_origins", [])
            changed = True
        elif api_key.startswith(_ALLOY_KEY_PREFIX):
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


def resolve_local_api_key(
    base_url: str, *, base_path: str | None = None, env: Mapping[str, str] | None = None,
) -> str | None:
    """Use an explicit environment key or read the key for a loopback oMLX endpoint."""
    env = os.environ if env is None else env
    if (key := env.get("OMLX_API_KEY")) and key.strip():
        return key
    try:
        if not _is_loopback_host(urlparse(base_url).hostname or ""):
            return None
        path = Path(base_path or env.get("OMLX_BASE_PATH") or "~/.omlx").expanduser()
        data = _read_json(path / "settings.json")
    except (OSError, ValueError):
        return None
    auth = data.get("auth") if isinstance(data, dict) else None
    key = auth.get("api_key") if isinstance(auth, dict) else None
    return key if isinstance(key, str) and key.strip() else None


def _serve(args: argparse.Namespace) -> None:
    from alloy.studio import compute_hardware_serve_defaults

    try:
        conn = socket.create_connection(("127.0.0.1", args.port), timeout=0.5)
    except ConnectionRefusedError:
        pass
    else:
        conn.close()
        raise RuntimeError(f"Port {args.port} is already in use.")

    # Benchmark / explicit profile mode still delegates to scripts/serve.sh
    if args.apply_profile or args.profile is not None:
        profile = args.profile or "codex-64gb"
        env = {"OMLX_PORT": str(args.port)}
        if args.memory_guard_gb is not None:
            env["OMLX_MEMORY_GUARD_GB"] = str(args.memory_guard_gb)
        _exec_script("serve.sh", profile, **env)
        return

    # Clean direct `omlx serve` launch: never touches ~/.omlx/model_settings.json
    venv = _venv(args.manifest["runtime"])
    omlx_candidate = Path(os.getenv("OMLX_BIN", str(venv / "bin" / "omlx"))).expanduser()
    omlx_bin = str(omlx_candidate) if omlx_candidate.is_file() else (shutil.which("omlx") or "")
    if not omlx_bin:
        raise RuntimeError("oMLX binary not found. Run 'alloy setup --no-download' first.")

    hw = compute_hardware_serve_defaults()
    guard_gb = args.memory_guard_gb if args.memory_guard_gb is not None else hw["auto_guard_gb"]
    guard_str = str(int(guard_gb)) if float(guard_gb).is_integer() else f"{guard_gb:g}"
    base_path = str(Path(os.getenv("OMLX_BASE_PATH", "~/.omlx")).expanduser())
    model_dir = str(Path(os.getenv("OMLX_MODEL_DIR", "~/.omlx/models")).expanduser())
    cache_dir = str(Path(os.getenv("OMLX_CACHE_DIR", "~/.omlx/cache")).expanduser())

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
        "--base-path", base_path,
        "--host", args.host,
        "--port", str(args.port),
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
    _ensure_loopback_admin_auth(base_path, args.host, env)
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
        out = _mcp_call_tool("alloy_get_model_settings", {"model_id": model_id})
        print(json.dumps(out, indent=2, ensure_ascii=False))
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
            "model_id": model_id,
            "settings": patch,
            "reload": bool(args.reload),
        })
        print(json.dumps(out, indent=2, ensure_ascii=False))
        return
    raise ValueError(f"Unknown model action: {args.model_action}")


def _speed_check_cmd(args: argparse.Namespace) -> None:
    from alloy.mcp_server import _call_tool as _mcp_call_tool

    os.environ["OMLX_BASE_URL"] = args.base_url
    model_id = ALIASES.get(args.model, args.model)
    out = _mcp_call_tool("alloy_speed_check", {
        "model_id": model_id,
        "prompt_tokens": args.prompt_tokens,
        "max_tokens": args.max_tokens,
    })
    print(json.dumps(out, indent=2, ensure_ascii=False))


def _sync_cmd(args: argparse.Namespace) -> None:
    from alloy.studio import sync_clients

    res = sync_clients(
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
    _exec_script("codex-launch.sh", args.model, "--", *args.codex_args)


def _pi(args: argparse.Namespace) -> None:
    """Configure local Pi (~/.pi/agent) and optionally enable T3 Code's Pi provider."""
    from alloy.studio import configure_pi

    res = configure_pi(
        args.manifest,
        model=args.model,
        thinking=args.thinking,
        base_url=args.base_url,
        configure_t3=args.configure_t3,
        dry_run=False,
    )
    print(f"Configured Pi at {res['agent_dir']} (default: omlx/{args.model}, thinking: {args.thinking})")
    if args.configure_t3:
        print(f"Enabled T3 Code Pi provider in {res['writes'][-1]['path']}")
    if args.launch:
        os.execvpe("pi", ["pi", "--model", f"omlx/{args.model}", "--thinking", args.thinking, *args.pi_args], os.environ)


def _gui(args: argparse.Namespace) -> None:
    """Open installed Alloy.app, or build & install when requested."""
    if platform.system() != "Darwin":
        raise RuntimeError("Studio GUI requires macOS.")
    installed_candidates = [
        Path("/Applications/Alloy.app"),
        Path.home() / "Applications" / "Alloy.app",
    ]
    needs_build = bool(args.rebuild or args.install or args.dmg or args.build_only)
    if not needs_build:
        installed = next((p for p in installed_candidates if p.is_dir()), None)
        if installed is not None:
            subprocess.run(["open", "-a", str(installed)], check=True)
            return

    studio_dir = ROOT / "apps" / "Alloy"
    build_script = studio_dir / "scripts" / "build-app.sh"
    if not build_script.is_file():
        raise RuntimeError(
            f"Alloy.app is not installed and build sources were not found at {build_script}. "
            "Reinstall with: curl -fsSL https://raw.githubusercontent.com/xdanny/alloy/main/scripts/install-alloy.sh | bash"
        )
    cmd = ["/bin/bash", str(build_script)]
    if args.rebuild:
        cmd.append("--rebuild")
    if args.install:
        cmd.append("--install")
    if args.dmg:
        cmd.append("--dmg")
    subprocess.run(cmd, cwd=str(studio_dir), check=True)
    app_candidates = [
        *(installed_candidates if args.install else []),
        studio_dir / ".build" / "Alloy.app",
        *installed_candidates,
    ]
    app_bundle = next((p for p in app_candidates if p.is_dir()), None)
    if app_bundle is None:
        raise RuntimeError("Built .app bundle not found in /Applications or apps/Alloy/.build/")
    if not args.build_only:
        subprocess.run(["open", "-a", str(app_bundle)], check=True)


def _bench(args: argparse.Namespace) -> None:
    runtime_python = _venv(args.manifest["runtime"]) / "bin" / "python"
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

    def model(value: str) -> str:
        slug = ALIASES.get(value, value)
        if slug not in pinned:
            raise argparse.ArgumentTypeError(f"unknown model {value!r} (aliases: {', '.join(ALIASES)})")
        return slug

    parser = argparse.ArgumentParser(prog="alloy", description=__doc__,
                                     epilog=f"Model aliases: {', '.join(ALIASES)}")
    commands = parser.add_subparsers(dest="command", required=True)

    doctor = commands.add_parser("doctor", help="Check hardware, oMLX kernels, models, and server health")
    doctor.add_argument("--base-url", default=_base_url())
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
    serve.add_argument("--host", default=os.getenv("OMLX_HOST") or "127.0.0.1")
    serve.add_argument("--port", type=_port, default=os.getenv("OMLX_PORT") or "8000")
    serve.add_argument("--memory-guard-gb", type=_memory, default=os.getenv("OMLX_MEMORY_GUARD_GB"))
    serve.set_defaults(run=_serve)

    configure = commands.add_parser("configure", help="Apply 64gb or 36gb model settings to running oMLX")
    configure.add_argument("--model", action="append", type=model, metavar="MODEL")
    configure.add_argument("--model-profile", choices=("64gb", "36gb"), default="64gb")
    configure.add_argument("--base-url", default=_base_url())
    configure.set_defaults(run=_configure)

    model_parser = commands.add_parser("model", help="Inspect or tune any local model's oMLX settings")
    model_sub = model_parser.add_subparsers(dest="model_action", required=True)
    m_settings = model_sub.add_parser("settings", help="Print a model's live oMLX settings and capabilities as JSON")
    m_settings.add_argument("model", metavar="MODEL")
    m_settings.add_argument("--base-url", default=_base_url())
    m_settings.set_defaults(run=_model_cmd)
    m_tune = model_sub.add_parser("tune", help="Patch a model's oMLX settings (e.g. --set temperature=0.8 --set dflash_block_size=6)")
    m_tune.add_argument("model", metavar="MODEL")
    m_tune.add_argument("--set", dest="set_pairs", action="append", required=True, metavar="KEY=VALUE")
    m_tune.add_argument("--reload", action="store_true", help="Unload and reload the model if currently loaded")
    m_tune.add_argument("--base-url", default=_base_url())
    m_tune.set_defaults(run=_model_cmd)

    speed_check = commands.add_parser("speed-check", help="Run a deterministic prefill + decode throughput check on a local model")
    speed_check.add_argument("model", metavar="MODEL")
    speed_check.add_argument("--prompt-tokens", type=int, default=1024)
    speed_check.add_argument("--max-tokens", type=int, default=128)
    speed_check.add_argument("--base-url", default=_base_url())
    speed_check.set_defaults(run=_speed_check_cmd)

    sync = commands.add_parser("sync", help="Sync live local models across connected harnesses (Pi, OpenCode, Codex profile)")
    sync.add_argument("--clients", nargs="*", choices=("pi", "opencode", "codex-profile", "t3"), default=None)
    sync.add_argument("--base-url", default=_base_url())
    sync.add_argument("--dry-run", action="store_true")
    sync.add_argument("--expected-hash", help="Require the configuration and catalog from this preview hash.")
    sync.add_argument("--json", action="store_true")
    sync.set_defaults(run=_sync_cmd)

    codex = commands.add_parser("codex", help="Launch Codex CLI against a local model")
    codex.add_argument("model", type=model, metavar="MODEL")
    codex.add_argument("codex_args", nargs=argparse.REMAINDER, metavar="-- CODEX_ARGS")
    codex.set_defaults(run=_codex)

    pi = commands.add_parser("pi", help="Configure local Pi (and optionally T3 Code) for oMLX models")
    pi.add_argument("--model", type=lambda v: ALIASES.get(v, v), default=STARTER, metavar="MODEL")
    pi.add_argument("--thinking", choices=("off", "minimal", "low", "medium", "high", "xhigh"), default="high")
    pi.add_argument("--base-url", default=_base_url())
    pi.add_argument("--configure-t3", action="store_true", help="Enable local Pi provider in ~/.t3/userdata/settings.json")
    pi.add_argument("--launch", action="store_true", help="Launch interactive Pi after writing config")
    pi.add_argument("pi_args", nargs=argparse.REMAINDER, metavar="-- PI_ARGS")
    pi.set_defaults(run=_pi)

    bench = commands.add_parser("bench", help="Benchmark serving, coding, and Codex")
    mode = bench.add_mutually_exclusive_group()
    mode.add_argument("--quick", dest="mode", action="store_const", const="--quick", default="--quick")
    mode.add_argument("--full", dest="mode", action="store_const", const="--full")
    bench.add_argument("--track", choices=("serving", "coding", "codex", "all"), default="all")
    bench.add_argument("--models", nargs="+", action="extend", metavar="MODEL")
    bench.add_argument("--base-url", default=_base_url())
    bench.add_argument("--thinking", choices=("off", "on"), default="off")
    bench.add_argument("--max-tokens", type=int)
    bench.add_argument("--codex-launcher", choices=("direct", "omlx"), default="omlx")
    bench.add_argument("--codex-timeout", type=float, default=180)
    bench.add_argument("--codex-max-turns", type=int, default=12)
    bench.set_defaults(run=_bench)

    gui = commands.add_parser("gui", help="Build, install, and launch Alloy.app")
    gui.add_argument("--rebuild", action="store_true", help="Force release rebuild of Alloy.app")
    gui.add_argument("--install", action="store_true", help="Install Alloy.app into /Applications (or ~/Applications)")
    gui.add_argument("--dmg", action="store_true", help="Also package a drag-to-Applications Alloy.dmg")
    gui.add_argument("--build-only", action="store_true", help="Build (and install if requested) without launching")
    gui.set_defaults(run=_gui)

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
