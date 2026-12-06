#!/usr/bin/env python3
"""Compare oMLX models across serving, Python coding, and Codex CLI tasks."""

from __future__ import annotations

import argparse
import hashlib
import itertools
import json
import os
import re
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TRACKS = ("serving", "coding", "codex")


def _safe_model_dir(model: str) -> str:
    if re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,80}", model):
        return model
    name = re.sub(r"[^a-zA-Z0-9._-]+", "-", model).strip(".-")[:65] or "model"
    return f"{name}-{hashlib.sha256(model.encode()).hexdigest()[:10]}"


def commands(args: argparse.Namespace, track: str, model: str, directory: Path) -> list[tuple[str, list[str], Path]]:
    common = ["--model", model, "--base-url", args.base_url]
    if track == "serving":
        return [
            ("run_serving", [*common, "--mode", args.mode, "--out", str(directory / "serving.json")],
             directory / "serving.json"),
            ("protocol_smoke", [*common, "--out", str(directory / "protocol.json")], directory / "protocol.json"),
        ]

    output = [*common, "--output-dir", str(directory)]
    if track == "coding":
        output += ["--endpoint", args.coding_endpoint, "--thinking", args.thinking, "--paired-ids-mode"]
        if args.max_tokens is not None:
            output += ["--max-tokens", str(args.max_tokens)]
        if args.mode == "quick":
            output += ["--limit", "2"]
        return [("run_coding", output, directory / "summary.json")]

    output += ["--launcher", args.codex_launcher, "--timeout", str(args.codex_timeout),
               "--max-turns", str(args.codex_max_turns)]
    if args.mode == "quick":
        output += ["--fixture", "py-pagination"]
    return [("run_codex_bench", output, directory / "summary.json")]


def _run_step(track: str, module: str, flags: list[str], artifact: Path, run_dir: Path) -> dict:
    artifact.parent.mkdir(parents=True, exist_ok=True)
    log = artifact.parent / f"{module}.log"
    print(f"{track}: {module} {flags[1]}", flush=True)
    with log.open("w", encoding="utf-8") as output:
        child = subprocess.run(
            [sys.executable, "-m", f"bench.{track}.{module}", *flags],
            cwd=ROOT, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
        )
    step = {
        "command": module,
        "exit_code": child.returncode,
        "log": str(log.relative_to(run_dir)),
        "artifact": str(artifact.relative_to(run_dir)) if artifact.exists() else None,
    }
    if artifact.exists():
        try:
            step["result"] = json.loads(artifact.read_text(encoding="utf-8"))
        except (ValueError, OSError) as exc:
            step["error"] = str(exc)
    if child.returncode or "result" not in step:
        print(f"  {module} exited with {child.returncode}; see {log}", file=sys.stderr, flush=True)
    return step


def _step_result(model: dict, track: str, module: str | None = None) -> dict:
    return next(
        (step.get("result") or {} for step in model["tracks"].get(track, [])
         if module is None or step["command"] == module),
        {},
    )


def paired_results(models: list[dict]) -> list[dict]:
    def by_prompt(model: dict) -> dict:
        return {
            (row["platform"], row["question_id"], row["prompt_sha256"]): row["passed"]
            for row in _step_result(model, "coding").get("paired_problems", [])
            if not row.get("request_error")
        }

    output = []
    for first, second in itertools.combinations(models, 2):
        left, right = by_prompt(first), by_prompt(second)
        shared = left.keys() & right.keys()
        if shared:
            wins = sum(left[key] and not right[key] for key in shared)
            losses = sum(right[key] and not left[key] for key in shared)
            output.append({
                "first_model": first["model"], "second_model": second["model"],
                "paired": len(shared), "wins": wins, "losses": losses, "ties": len(shared) - wins - losses,
            })
    return output


def _median(rows: list[dict], key: str) -> float | None:
    values = [row[key] for row in rows if isinstance(row.get(key), (int, float))]
    return statistics.median(values) if values else None


def _cell(value) -> str:
    if value is None:
        return "—"
    if isinstance(value, float):
        return f"{value:.3f}"
    return str(value).replace("|", r"\|").replace("\n", " ")


def _ratio(numerator, denominator) -> str | None:
    return f"{numerator}/{denominator}" if numerator is not None and denominator is not None else None


def _table(columns: tuple[str, ...], rows: list[tuple]) -> list[str]:
    return [
        "| " + " | ".join(columns) + " |",
        "| " + " | ".join("---" for _ in columns) + " |",
        *("| " + " | ".join(map(_cell, row)) + " |" for row in rows),
        "",
    ]


def markdown(summary: dict) -> str:
    models = summary["models"]
    lines = [f"# oMLX benchmark {summary['run_id']}", "", f"Mode **{summary['mode']}**", ""]
    if "serving" in summary["tracks"]:
        rows = []
        for model in models:
            result = _step_result(model, "serving", "run_serving")
            protocol = _step_result(model, "serving", "protocol_smoke").get("flows", {})
            rows.append((
                model["model"], _median(result.get("solo_decode", []), "decode_tokens_per_second"),
                _ratio(sum(flow.get("status") == "passed" for flow in protocol.values()), len(protocol)) if protocol else None,
                len(result["errors"]) if "errors" in result else None,
            ))
        lines += ["## Serving", "", *_table(("Model", "Median decode tok/s", "Protocol flows passed", "Serving errors"), rows)]
    if "coding" in summary["tracks"]:
        rows = []
        for model in models:
            result = _step_result(model, "coding")
            rows.append((
                model["model"], _ratio(result.get("passed"), result.get("sample_size")),
                result.get("pass_at_1"), result.get("median_latency_s"), result.get("request_errors"),
            ))
        lines += ["## LiveCodeBench Lite", "", *_table(("Model", "Passed", "Pass@1", "Median latency (s)", "Request errors"), rows)]
        if summary["coding_pairs"]:
            comparisons = [
                (p["first_model"], p["second_model"], p["paired"], p["wins"], p["losses"], p["ties"])
                for p in summary["coding_pairs"]
            ]
            lines += [
                "### Paired results for the first model", "",
                *_table(("First model", "Second model", "Pairs", "Wins", "Losses", "Ties"), comparisons),
            ]
    if "codex" in summary["tracks"]:
        rows = []
        for model in models:
            result = _step_result(model, "codex")
            trials = result.get("results", [])
            rows.append((
                model["model"], _ratio(result.get("solved"), result.get("trials")),
                _median(trials, "elapsed_s"), _median(trials, "turns"), _median(trials, "cache_hit_ratio"),
                sum(row["raw_markup_leak"] for row in trials) if trials else None,
                sum(row["timeout"] for row in trials) if trials else None,
            ))
        lines += [
            "## Codex CLI", "",
            *_table(("Model", "Solved", "Median elapsed (s)", "Median requests", "Median cache hit ratio", "Markup leaks", "Timeouts"), rows),
        ]
    errors = [
        (model["model"], track, step["command"], step["exit_code"], step["log"])
        for model in models for track, steps in model["tracks"].items() for step in steps
        if step["exit_code"] or "result" not in step
    ]
    if errors:
        lines += ["## Runner errors", "", *_table(("Model", "Track", "Command", "Exit", "Log"), errors)]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    mode = cli.add_mutually_exclusive_group()
    mode.add_argument("--quick", action="store_const", const="quick", dest="mode", default="quick",
                      help="Run the quick serving profile, two Python problems, and the pagination fixture")
    mode.add_argument("--full", action="store_const", const="full", dest="mode",
                      help="Run full serving, all 12 Python problems, and all three Codex fixtures")
    cli.add_argument("--track", choices=(*TRACKS, "all"), default="all")
    cli.add_argument("--models", nargs="+", action="extend", help="Defaults to the exact slugs in locks/manifest.json")
    cli.add_argument("--base-url", default=os.environ.get("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cli.add_argument("--run-id", default=datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ"))
    cli.add_argument("--results-dir", type=Path, default=ROOT / "results")
    cli.add_argument("--coding-endpoint", choices=("chat/completions", "responses"), default="chat/completions")
    cli.add_argument("--thinking", choices=("off", "on"), default="off")
    cli.add_argument("--max-tokens", type=int, help="Coding output cap (default: 1024 off, 16384 on)")
    cli.add_argument("--codex-launcher", choices=("direct", "omlx"), default="omlx")
    cli.add_argument("--codex-timeout", type=float, default=180)
    cli.add_argument("--codex-max-turns", type=int, default=12)
    args = cli.parse_args(argv)
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}", args.run_id):
        cli.error("--run-id must be 1–80 letters, digits, periods, underscores, or hyphens")
    if min(args.codex_timeout, args.codex_max_turns, 1 if args.max_tokens is None else args.max_tokens) <= 0:
        cli.error("limits must be positive")

    manifest = ROOT / "locks" / "manifest.json"
    models = args.models or [record["slug"] for record in json.loads(manifest.read_text())["models"]]
    models = list(dict.fromkeys(models))
    tracks = TRACKS if args.track == "all" else (args.track,)
    run_dir = args.results_dir.expanduser().resolve() / args.run_id
    try:
        run_dir.mkdir(parents=True)
    except FileExistsError:
        cli.error(f"Run directory already exists: {run_dir}")

    summary = {
        "schema_version": 1, "run_id": args.run_id, "mode": args.mode, "tracks": tracks,
        "base_url": args.base_url, "started_utc": datetime.now(timezone.utc).isoformat(),
        "models": [],
    }
    for model in models:
        results = {"model": model, "tracks": {}}
        summary["models"].append(results)
        for track in tracks:
            directory = run_dir / _safe_model_dir(model) / track
            results["tracks"][track] = [
                _run_step(track, module, flags, artifact, run_dir)
                for module, flags, artifact in commands(args, track, model, directory)
            ]
    summary["finished_utc"] = datetime.now(timezone.utc).isoformat()
    summary["coding_pairs"] = paired_results(summary["models"])
    (run_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    (run_dir / "summary.md").write_text(markdown(summary), encoding="utf-8")
    print(run_dir / "summary.md")
    return int(any(
        step["exit_code"] or "result" not in step
        for model in summary["models"] for steps in model["tracks"].values() for step in steps
    ))


if __name__ == "__main__":
    raise SystemExit(main())
