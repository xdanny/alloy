"""Run local Apple Silicon MLX coding models via oMLX across Pi, Codex, OpenCode, and Claude Code."""

from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import socket
import subprocess
import sys
from typing import Any

from alloy import diagnostics, harnesses, models as model_ops, omlx, onboarding, profiles, skill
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


def _exec_script(script: str, *args: str, python: str | None = None, **env: str) -> None:
    path = str(ROOT / "scripts" / script)
    command = [python, path, *args] if python else [path, *args]
    os.execvpe(command[0], command, os.environ | env)


def _emit_json(payload: Any) -> None:
    print(json.dumps(payload, indent=2, ensure_ascii=False))


def _reconcile_harnesses_safely(manifest: dict, base_url: str, *, env: dict[str, str] | None = None) -> list[str]:
    try:
        return harnesses.reconcile_loopback_auth(manifest, base_url, env=env)
    except Exception as exc:
        print(f"Warning: could not auto-sync oMLX API key to harnesses: {exc}", file=sys.stderr)
        return []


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


def _init_cmd(args: argparse.Namespace) -> None:
    res = onboarding.run_init(
        args.manifest,
        base_url=args.base_url,
        clients=args.clients,
        models=args.models,
        all_models=args.all,
        download=not args.no_download,
        install_runtime=args.install_runtime,
        install_skill_flag=not args.no_skill,
        skill_targets=args.skill_target,
        dry_run=args.dry_run,
        expected_hash=args.expected_hash,
    )
    if args.json:
        _emit_json(res)
        return

    rec = res["hardware"]["recommendation"]
    prefix = "[dry-run] " if res["dry_run"] else ""
    print(f"{prefix}Hardware: {res['hardware']['ram_gb']:g} GiB RAM -> recommended {rec['alias']} ({rec['model_profile']} profile)")
    print(f"{prefix}oMLX runtime: {res['omlx']['runtime']['status']} ({res['omlx']['base_path']}, auth={res['omlx']['auth']})")
    dl = res["download"]
    if dl["models"]:
        print(f"{prefix}Models ({dl['status']}): {', '.join(dl['models'])}")
    sync_clients = res["sync"].get("synced_clients") or []
    print(f"{prefix}Harnesses synced: {', '.join(sync_clients) or 'none'}")
    if res["skill"]:
        print(f"{prefix}Skill installed: {', '.join(res['skill'].get('paths') or [])}")
    if res["next_steps"]:
        print("Next steps:")
        for step in res["next_steps"]:
            print(f"  - {step}")


def _doctor_cmd(args: argparse.Namespace) -> None:
    report = diagnostics.collect_report(
        args.manifest,
        base_url=args.base_url,
        check_updates=args.check_updates,
    )
    fix_result = None
    if args.fix:
        fix_result = diagnostics.apply_fixes(
            args.manifest,
            report,
            base_url=args.base_url,
            dry_run=args.dry_run,
        )
        if not args.dry_run and fix_result["fixed_count"]:
            report = diagnostics.collect_report(
                args.manifest,
                base_url=args.base_url,
                check_updates=args.check_updates,
            )

    if args.json:
        payload = {"report": report, "fix": fix_result} if fix_result is not None else report
        _emit_json(payload)
        return

    print(diagnostics.format_report(report))
    if fix_result is not None:
        prefix = "Would apply" if fix_result["dry_run"] else "Applied"
        if fix_result["actions"]:
            names = ", ".join(a["action"] for a in fix_result["actions"])
            print(f"{prefix} {fix_result['fixed_count']} fix(es): {names}")
        else:
            print("No auto-fixable issues found.")


def _serve_cmd(args: argparse.Namespace) -> None:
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

    omlx_bin = omlx.find_binary(args.manifest, base_path=base_path)
    if not omlx_bin:
        raise RuntimeError("oMLX binary not found. Run 'alloy init --install-runtime' or install oMLX.app first.")

    model_dir = omlx.resolve_model_dirs(base_path=base_path)[0]
    cache_default = str(cache_cfg.get("ssd_cache_dir") or (base_path / "cache"))
    cache_dir = Path(os.getenv("OMLX_CACHE_DIR", cache_default)).expanduser()

    if args.apply_profile or args.profile is not None:
        profile = args.profile or "codex-64gb"
        model_profile = os.getenv("OMLX_MODEL_PROFILE") or ("36gb" if profile == "codex-36gb" else "64gb")
        profile_args = profiles.apply_offline(
            args.manifest,
            base_path=base_path,
            model_profile=model_profile,
            server_profile=profile,
            host=host,
        )
        if args.memory_guard_gb is not None:
            guard_str = str(int(args.memory_guard_gb)) if float(args.memory_guard_gb).is_integer() else f"{args.memory_guard_gb:g}"
            guard_args = ["--memory-guard-gb", guard_str]
        else:
            guard_args = profiles.default_memory_guard_for_profile(profile)
        argv, env = omlx.build_serve_command(
            omlx_bin,
            base_path=base_path,
            host=host,
            port=port,
            model_dir=model_dir,
            cache_dir=cache_dir,
            memory_guard_args=guard_args,
            extra_args=profile_args,
            cache_enabled=(profile != "bench-nocache"),
            write_through=(not profile.startswith("bench-")),
        )
    else:
        hw = omlx.compute_hardware_serve_defaults()
        guard_gb = args.memory_guard_gb if args.memory_guard_gb is not None else hw["auto_guard_gb"]
        guard_str = str(int(guard_gb)) if float(guard_gb).is_integer() else f"{guard_gb:g}"
        argv, env = omlx.build_serve_command(
            omlx_bin,
            base_path=base_path,
            host=host,
            port=port,
            model_dir=model_dir,
            cache_dir=cache_dir,
            memory_guard_args=["--memory-guard-gb", guard_str],
            extra_args=[
                "--hot-cache-max-size", hw["hot_cache_max_size"],
                "--hot-cache-write-through",
                "--paged-ssd-cache-max-size", hw["ssd_cache_max_size"],
            ],
        )
        omlx.ensure_loopback_auth(base_path, host, env)

    if synced := _reconcile_harnesses_safely(args.manifest, connect_url, env=env):
        print(f"Synced oMLX API key to: {', '.join(synced)}", flush=True)
    os.execvpe(argv[0], argv, env)


def _sync_cmd(args: argparse.Namespace) -> None:
    preferred = ALIASES.get(args.model, args.model) if args.model else None
    if args.make_default and args.clients and len(args.clients) == 1:
        res = harnesses.configure_harness(
            args.manifest,
            client=args.clients[0],
            model=preferred,
            thinking=args.thinking,
            base_url=args.base_url,
            make_default=True,
            dry_run=args.dry_run,
            expected_hash=args.expected_hash,
        )
    else:
        res = harnesses.sync_harnesses(
            args.manifest,
            clients=args.clients,
            preferred_model=preferred,
            base_url=args.base_url,
            dry_run=args.dry_run,
            expected_hash=args.expected_hash,
        )

    if args.json:
        _emit_json(res)
        return
    action = "Would sync" if args.dry_run else "Synced"
    synced = res.get("synced_clients") or ([res["client"]] if res.get("client") else [])
    clients_str = ", ".join(synced) or "no configured harnesses"
    model_count = len(res.get("discovered_models") or res.get("managed_models") or [])
    src = f" ({res['source']})" if res.get("source") else ""
    print(f"{action} {model_count} local model(s){src} -> {clients_str}")
    for w in res.get("warnings") or []:
        print(f"Warning: {w}", file=sys.stderr)


def _run_cmd(args: argparse.Namespace) -> None:
    model_slug = (
        ALIASES.get(args.model, args.model)
        if args.model
        else onboarding.choose_default_model(args.manifest, base_url=args.base_url)
    )
    cmd = harnesses.build_launch_command(
        args.manifest,
        client=args.client,
        model=model_slug,
        thinking=args.thinking,
        context_window=args.context,
        base_url=args.base_url,
        opus_model=ALIASES.get(args.opus, args.opus) if args.opus else None,
        sonnet_model=ALIASES.get(args.sonnet, args.sonnet) if args.sonnet else None,
        haiku_model=ALIASES.get(args.haiku, args.haiku) if args.haiku else None,
        cross_session=args.cross_session,
        cwd=args.cwd,
        extra_args=tuple(args.harness_args),
    )
    if args.json:
        _emit_json({"model": model_slug, **cmd})
        return
    if args.print_only:
        print(cmd["shell"])
        return

    harness = harnesses.get_harness(args.client)
    if args.client in ("pi", "opencode"):
        _, target_v1_url, _ = omlx.normalize_urls(args.base_url)
        ep = harness.read_endpoint_state()
        if ep is None or (ep.base_url or "").rstrip("/") != target_v1_url.rstrip("/"):
            harnesses.sync_harnesses(
                args.manifest,
                clients=[harness.sync_id],
                preferred_model=model_slug,
                base_url=args.base_url,
                dry_run=False,
            )
    _reconcile_harnesses_safely(args.manifest, args.base_url)
    exec_env = os.environ | {k: str(v) for k, v in (cmd.get("env") or {}).items()}
    if args.cwd and args.client != "codex":
        os.chdir(args.cwd)
    os.execvpe(cmd["argv"][0], cmd["argv"], exec_env)


def _model_cmd(args: argparse.Namespace) -> None:
    action = args.model_action
    if action == "list":
        res = omlx.discover_models(args.base_url, manifest=args.manifest)
        if args.json:
            _emit_json(res)
            return
        found = res.get("models") or []
        if not found:
            print(f"No local models discovered ({res.get('source')}). Run `alloy model pull` or open oMLX.app.")
            return
        print(f"Local models ({res.get('source')}, {len(found)}):")
        for m in found:
            flags = [f for f, on in (("loaded", m.get("loaded")), ("vision", m.get("vision")), ("reasoning", m.get("reasoning"))) if on]
            suffix = f" [{', '.join(flags)}]" if flags else ""
            ctx = f" ctx={m['context_window']:,}" if m.get("context_window") else ""
            print(f"  - {m['id']}{ctx}{suffix}")
        return

    if action == "pull":
        ram_gb = float(omlx.compute_hardware_serve_defaults()["physical_gb"])
        default_slug = profiles.recommend_for_ram(ram_gb)["model"]
        slugs = None if args.all else list(dict.fromkeys(args.models or [default_slug]))
        written = omlx.download_models(args.manifest, slugs=slugs)
        if args.json:
            _emit_json({"downloaded": [str(p) for p in written]})
        return

    if action == "profile":
        ram_gb = float(omlx.compute_hardware_serve_defaults()["physical_gb"])
        model_profile = args.model_profile or profiles.recommend_for_ram(ram_gb)["model_profile"]
        profiles.apply_online(
            args.manifest,
            base_url=args.base_url,
            model_profile=model_profile,
            models=args.model or None,
        )
        if args.json:
            _emit_json({"ok": True, "model_profile": model_profile, "models": args.model or "all_present"})
        return

    if action == "search":
        _emit_json(model_ops.search_hf(
            args.query,
            limit=args.limit,
            mlx_only=not args.all_formats,
            fit_my_mac=not args.no_fit_filter,
            base_url=args.base_url,
        ))
        return

    model_id = ALIASES.get(args.model, args.model)
    if action == "load":
        _emit_json(model_ops.load_model(model_id, base_url=args.base_url))
        return
    if action == "unload":
        _emit_json(model_ops.unload_model(model_id, base_url=args.base_url))
        return
    if action == "settings":
        _emit_json(model_ops.get_model_settings(model_id, base_url=args.base_url))
        return
    if action == "apply-specs":
        _emit_json(model_ops.apply_suggested_specs(
            model_id, ram_profile=args.ram_profile, reload=not args.no_reload, base_url=args.base_url,
        ))
        return
    if action == "speed":
        _emit_json(model_ops.speed_check(
            model_id, prompt_tokens=args.prompt_tokens, max_tokens=args.max_tokens, base_url=args.base_url,
        ))
        return
    if action == "test":
        _emit_json(model_ops.quick_test(
            model_id, args.prompt, max_tokens=args.max_tokens, thinking=args.thinking, base_url=args.base_url,
        ))
        return
    if action == "tune":
        patch: dict[str, object] = {}
        for item in args.set_pairs or []:
            if "=" not in item:
                raise ValueError(f"Expected KEY=VALUE for --set, got {item!r}")
            k, v = item.split("=", 1)
            patch[k.strip()] = _parse_kv_value(v.strip())
        if not patch:
            raise ValueError("Provide at least one --set KEY=VALUE pair.")
        _emit_json(model_ops.update_model_settings(model_id, patch, reload=bool(args.reload), base_url=args.base_url))
        return
    raise ValueError(f"Unknown model action: {action}")


def _skill_cmd(args: argparse.Namespace) -> None:
    action = getattr(args, "skill_action", None)
    live_report = diagnostics.collect_report(args.manifest, base_url=args.base_url) if getattr(args, "live", False) else None
    if action in (None, "print"):
        sys.stdout.write(skill.render_skill(live_report=live_report))
        return
    if action == "install":
        res = skill.install_skill(
            targets=args.target,
            dry_run=args.dry_run,
            expected_hash=args.expected_hash,
            live_report=live_report,
        )
        if args.json:
            _emit_json(res)
            return
        verb = "Would install" if args.dry_run else "Installed"
        print(f"{verb} Alloy SKILL.md -> {', '.join(res['paths'])}")
        return
    raise ValueError(f"Unknown skill action: {action}")


def _bench_cmd(args: argparse.Namespace) -> None:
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
    pinned = {entry["slug"] for entry in manifest["models"]}
    default_base_url = omlx.resolve_base_url()

    def model(value: str) -> str:
        slug = ALIASES.get(value, value)
        if slug not in pinned:
            raise argparse.ArgumentTypeError(f"unknown model {value!r} (aliases: {', '.join(ALIASES)})")
        return slug

    parser = argparse.ArgumentParser(
        prog="alloy",
        description=__doc__,
        epilog=f"Model aliases: {', '.join(ALIASES)}",
    )
    commands = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    # 1. init
    init_p = commands.add_parser("init", help="One-command hardware-aware setup (oMLX, model, harnesses, skill)")
    init_sel = init_p.add_mutually_exclusive_group()
    init_sel.add_argument("--models", nargs="+", action="extend", type=model, metavar="MODEL")
    init_sel.add_argument("--all", action="store_true", help="Download all pinned models and drafts")
    init_sel.add_argument("--no-download", action="store_true", help="Skip downloading model snapshots")
    init_p.add_argument("--clients", nargs="*", choices=("pi", "opencode", "codex", "codex-profile", "claude"), default=None)
    init_p.add_argument("--install-runtime", action="store_true", help="Force installing pinned oMLX venv even if oMLX.app exists")
    init_p.add_argument("--no-skill", action="store_true", help="Skip installing Alloy's Agent Skill (SKILL.md)")
    init_p.add_argument("--skill-target", nargs="+", choices=("agents", "pi", "claude", "codex", "all"), default=None)
    init_p.add_argument("--base-url", default=default_base_url)
    init_p.add_argument("--dry-run", action="store_true", help="Preview setup plan without modifying files or downloading")
    init_p.add_argument("--expected-hash", help="Require harness sync preview hash to match before writing")
    init_p.add_argument("--json", action="store_true", help="Emit structured JSON output")
    init_p.set_defaults(run=_init_cmd)

    # 2. serve
    serve = commands.add_parser("serve", help="Start oMLX cleanly (or reuse running oMLX.app + auto-heal keys)")
    serve.add_argument("--profile", choices=("codex-64gb", "codex-36gb", "bench-nocache", "bench-ssd-only"), default=None)
    serve.add_argument("--apply-profile", action="store_true", help="Apply offline benchmark profile before starting")
    serve.add_argument("--host", default=None)
    serve.add_argument("--port", type=_port, default=None)
    serve.add_argument("--memory-guard-gb", type=_memory, default=os.getenv("OMLX_MEMORY_GUARD_GB"))
    serve.set_defaults(run=_serve_cmd)

    # 3. doctor
    doctor = commands.add_parser("doctor", help="Inspect hardware, oMLX, models, and harnesses (--json, --fix)")
    doctor.add_argument("--base-url", default=default_base_url)
    doctor.add_argument("--fix", action="store_true", help="Auto-repair safe issues (loopback API key, harness drift)")
    doctor.add_argument("--dry-run", action="store_true", help="Preview --fix actions without writing")
    doctor.add_argument("--check-updates", action="store_true", help="Also check installed harness versions against npm")
    doctor.add_argument("--json", action="store_true", help="Emit full structured diagnostic JSON")
    doctor.set_defaults(run=_doctor_cmd)

    # 4. sync
    sync = commands.add_parser("sync", help="Sync live local models & API keys across harnesses")
    sync.add_argument("--clients", nargs="*", choices=("pi", "opencode", "codex", "codex-profile"), default=None)
    sync.add_argument("--model", default=None, help="Preferred model alias or slug")
    sync.add_argument("--thinking", choices=("off", "minimal", "low", "medium", "high", "xhigh"), default="high")
    sync.add_argument("--make-default", action="store_true", help="Set --model as default when syncing a single client")
    sync.add_argument("--base-url", default=default_base_url)
    sync.add_argument("--dry-run", action="store_true")
    sync.add_argument("--expected-hash", help="Require the configuration and catalog from this preview hash")
    sync.add_argument("--json", action="store_true")
    sync.set_defaults(run=_sync_cmd)

    # 5. run
    run_p = commands.add_parser("run", help="Launch Pi, Codex, OpenCode, or Claude against a local model")
    run_p.add_argument("client", choices=("pi", "codex", "opencode", "claude"))
    run_p.add_argument("--model", default=None, help="Model alias or slug (auto-picks loaded/recommended if omitted)")
    run_p.add_argument("--thinking", choices=("off", "minimal", "low", "medium", "high", "xhigh"), default="high")
    run_p.add_argument("--context", type=int, default=1_048_576)
    run_p.add_argument("--base-url", default=default_base_url)
    run_p.add_argument("--opus", default=None)
    run_p.add_argument("--sonnet", default=None)
    run_p.add_argument("--haiku", default=None)
    run_p.add_argument("--cross-session", action="store_true")
    run_p.add_argument("--cwd", default=None)
    run_p.add_argument("--print", dest="print_only", action="store_true", help="Print launch shell command without executing")
    run_p.add_argument("--json", action="store_true", help="Emit launch argv/env/shell as JSON without executing")
    run_p.add_argument("harness_args", nargs="*", metavar="HARNESS_ARGS")
    run_p.set_defaults(run=_run_cmd)

    # 6. model
    model_parser = commands.add_parser("model", help="List, pull, load, tune, profile, speed-check, search, or test models")
    model_sub = model_parser.add_subparsers(dest="model_action", required=True)

    m_list = model_sub.add_parser("list", help="List local models discovered from live oMLX or model_dirs")
    m_list.add_argument("--base-url", default=default_base_url)
    m_list.add_argument("--json", action="store_true")
    m_list.set_defaults(run=_model_cmd)

    m_pull = model_sub.add_parser("pull", help="Download pinned model snapshot(s) and matching DFlash2 draft(s)")
    m_pull.add_argument("models", nargs="*", type=model, metavar="MODEL")
    m_pull.add_argument("--all", action="store_true", help="Download all pinned models and drafts")
    m_pull.add_argument("--json", action="store_true")
    m_pull.set_defaults(run=_model_cmd)

    for action_name, help_msg in (("load", "Load a local model into unified memory"), ("unload", "Unload a model from unified memory")):
        sub_p = model_sub.add_parser(action_name, help=help_msg)
        sub_p.add_argument("model", metavar="MODEL")
        sub_p.add_argument("--base-url", default=default_base_url)
        sub_p.set_defaults(run=_model_cmd)

    m_settings = model_sub.add_parser("settings", help="Print a model's live oMLX settings and capabilities as JSON")
    m_settings.add_argument("model", metavar="MODEL")
    m_settings.add_argument("--base-url", default=default_base_url)
    m_settings.set_defaults(run=_model_cmd)

    m_tune = model_sub.add_parser("tune", help="Patch a model's oMLX settings (e.g. --set temperature=1.0)")
    m_tune.add_argument("model", metavar="MODEL")
    m_tune.add_argument("--set", dest="set_pairs", action="append", required=True, metavar="KEY=VALUE")
    m_tune.add_argument("--reload", action="store_true", help="Unload and reload the model if currently loaded")
    m_tune.add_argument("--base-url", default=default_base_url)
    m_tune.set_defaults(run=_model_cmd)

    m_specs = model_sub.add_parser("apply-specs", help="Apply hardware-aware DFlash2/PLE/sampling specs to a model")
    m_specs.add_argument("model", metavar="MODEL")
    m_specs.add_argument("--ram-profile", choices=("64gb", "36gb"), default=None)
    m_specs.add_argument("--no-reload", action="store_true")
    m_specs.add_argument("--base-url", default=default_base_url)
    m_specs.set_defaults(run=_model_cmd)

    m_prof = model_sub.add_parser("profile", help="Apply 64gb or 36gb profile to running oMLX (auto-detects RAM if omitted)")
    m_prof.add_argument("--model-profile", choices=("64gb", "36gb"), default=None)
    m_prof.add_argument("--model", action="append", type=model, metavar="MODEL")
    m_prof.add_argument("--base-url", default=default_base_url)
    m_prof.add_argument("--json", action="store_true")
    m_prof.set_defaults(run=_model_cmd)

    m_speed = model_sub.add_parser("speed", help="Run a deterministic prefill + decode throughput check")
    m_speed.add_argument("model", metavar="MODEL")
    m_speed.add_argument("--prompt-tokens", type=int, default=1024)
    m_speed.add_argument("--max-tokens", type=int, default=128)
    m_speed.add_argument("--base-url", default=default_base_url)
    m_speed.set_defaults(run=_model_cmd)

    m_search = model_sub.add_parser("search", help="Search Hugging Face for MLX checkpoints fitting this Mac")
    m_search.add_argument("query")
    m_search.add_argument("--limit", type=int, default=10)
    m_search.add_argument("--all-formats", action="store_true")
    m_search.add_argument("--no-fit-filter", action="store_true")
    m_search.add_argument("--base-url", default=default_base_url)
    m_search.set_defaults(run=_model_cmd)

    m_test = model_sub.add_parser("test", help="Send a quick chat prompt to a local model")
    m_test.add_argument("model", metavar="MODEL")
    m_test.add_argument("prompt")
    m_test.add_argument("--max-tokens", type=int, default=256)
    m_test.add_argument("--thinking", action="store_true")
    m_test.add_argument("--base-url", default=default_base_url)
    m_test.set_defaults(run=_model_cmd)

    # 7. skill
    skill_p = commands.add_parser("skill", help="Print or install the Alloy Agent Skill (SKILL.md)")
    skill_p.add_argument("--live", action="store_true", help="Append live machine snapshot to SKILL.md")
    skill_p.add_argument("--base-url", default=default_base_url)
    skill_p.set_defaults(run=_skill_cmd)
    skill_sub = skill_p.add_subparsers(dest="skill_action")
    sk_print = skill_sub.add_parser("print", help="Print SKILL.md to stdout")
    sk_print.add_argument("--live", action="store_true")
    sk_print.add_argument("--base-url", default=default_base_url)
    sk_print.set_defaults(run=_skill_cmd)
    sk_install = skill_sub.add_parser("install", help="Install SKILL.md into ~/.agents/skills (or pi/claude/codex/all)")
    sk_install.add_argument("--target", nargs="+", choices=("agents", "pi", "claude", "codex", "all"), default=None)
    sk_install.add_argument("--live", action="store_true")
    sk_install.add_argument("--base-url", default=default_base_url)
    sk_install.add_argument("--dry-run", action="store_true")
    sk_install.add_argument("--expected-hash")
    sk_install.add_argument("--json", action="store_true")
    sk_install.set_defaults(run=_skill_cmd)

    # 8. bench
    bench = commands.add_parser("bench", help="Benchmark serving, LiveCodeBench, and Codex")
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
    bench.set_defaults(run=_bench_cmd)

    return parser


def main(argv: list[str] | None = None) -> int:
    manifest = _read_json(ROOT / "locks" / "manifest.json")
    parser = _parser(manifest)
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    passthrough: list[str] = []
    if raw_argv and raw_argv[0] == "run" and "--" in raw_argv:
        sep = raw_argv.index("--")
        passthrough = raw_argv[sep + 1:]
        raw_argv = raw_argv[:sep]
    args = parser.parse_args(raw_argv)
    if passthrough:
        args.harness_args = [*(getattr(args, "harness_args", None) or []), *passthrough]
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
