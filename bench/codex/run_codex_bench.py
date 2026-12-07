#!/usr/bin/env python3
"""Run real Codex CLI trials and grade their resulting repositories."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from alloy.cli import resolve_local_api_key
from bench.codex.responses_proxy import ResponsesProxy
from bench.codex.verify_fixtures import FIXTURES, HERE, grade_fixture, process_env, stop_group, verify_fixture

PROMPTS = {
    "py-pagination": (
        "Fix catalog pagination and export in this repository. Yield all items, including the final "
        "page. A missing or empty next_cursor ends pagination after that page. Follow a nonempty "
        "cursor even if the current page is empty. Across pages, deduplicate by item id, retaining "
        "the first record and original order. Make --limit cap unique output records without "
        "fetching unnecessary pages, including zero. Keep the existing page size and CLI JSON interface. "
        "Fix the production code and run the existing tests."
    ),
    "ts-ndjson-stream": (
        "Fix the incremental NDJSON decoder through the existing NdjsonParser API. It must handle "
        "arbitrary Uint8Array chunk boundaries, including inside multi-byte UTF-8 characters and CRLF "
        "separators. push must return complete records as soon as possible. Skip empty LF or CRLF "
        "frames. flush must return a final nonempty unterminated record once, and malformed JSON "
        "must still raise SyntaxError. Fix the production code and run the existing tests."
    ),
    "rs-utf8-offsets": (
        "Fix this crate's byte-offset and source-position conversions and Span::from_offsets. "
        "Use zero-based lines and UTF-16 columns, with LF and CRLF as line endings. A position at "
        "line end maps to the first byte of the terminator. Reject offsets inside UTF-8 characters "
        "or inside CRLF, and reject UTF-16 columns inside surrogate pairs or beyond the line. "
        "Support EOF both with and without a final newline. Spans use end-exclusive byte ranges and "
        "must reject reversed or invalid bounds. Fix the production code and run the existing tests."
    ),
}
MARKUP = re.compile(r"<\s*(?:/?tool_call\b|function\s*=|/?invoke\b)", re.IGNORECASE)
MALFORMED = re.compile(
    r"(?:invalid|malformed|parse|deserialize)\w*[^\n]*\b(?:tool|arguments)\b|unrecoverable tool call",
    re.IGNORECASE,
)
TOOL_TYPES = {"command_execution", "file_change", "mcp_tool_call", "dynamic_tool_call", "web_search"}


def _git(workspace: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-c", "core.hooksPath=" + os.devnull, *args],
        cwd=workspace, env=process_env(workspace), stderr=subprocess.PIPE, text=True,
    )


def fresh_workspace(fixture: str, workspace: Path) -> str:
    shutil.copytree(
        HERE / "fixtures" / fixture, workspace,
        ignore=shutil.ignore_patterns("target", "node_modules", "__pycache__", ".git"),
    )
    _git(workspace, "init", "--quiet")
    _git(workspace, "add", "-A")
    _git(workspace, "-c", "user.name=Benchmark", "-c", "user.email=bench@example.invalid", "commit", "-qm", "init")
    return _git(workspace, "rev-parse", "HEAD").strip()


def diff_lines(workspace: Path, baseline: str) -> int:
    _git(workspace, "add", "-N", "--all")
    changes = _git(workspace, "diff", "--no-ext-diff", "--no-renames", "--numstat", baseline)
    return sum(int(part) for line in changes.splitlines() for part in line.split("\t")[:2] if part.isdigit())


def write_catalog(home: Path, model: str, context_window: int | None) -> Path:
    entry = {
        "slug": model,
        "display_name": model,
        "description": "Local model served by oMLX.",
        "visibility": "list",
        "supported_in_api": True,
        "priority": 0,
        "base_instructions": (
            "You are a coding agent assigned to fix a repository. Inspect the relevant files, "
            "make focused edits with the available shell tool, verify your changes, and report the result."
        ),
        "shell_type": "shell_command",
        "supported_reasoning_levels": [],
        "support_verbosity": False,
        "apply_patch_tool_type": None,
        "truncation_policy": {"mode": "bytes", "limit": 10_000},
        "experimental_supported_tools": [],
        "include_apps_usage_instructions": False,
        "input_modalities": ["text"],
    }
    if context_window:
        entry["context_window"] = context_window
    path = home / "model-catalog.json"
    path.write_text(json.dumps({"models": [entry]}) + "\n", encoding="utf-8")
    return path


def write_config(codex_home: Path, root: Path) -> None:
    # A named workspace profile preserves workspace-write and denies reads of the
    # source repository, including grader code and patches. --sandbox would override it.
    (codex_home / "config.toml").write_text(
        'approval_policy = "never"\n'
        'default_permissions = "benchmark"\n'
        'web_search = "disabled"\n'
        '\n[features]\nmulti_agent_v2 = false\ngoals = false\n'
        '\n[agents]\nenabled = false\n'
        '\n[permissions.benchmark]\nextends = ":workspace"\n'
        '\n[permissions.benchmark.filesystem]\n'
        f'{json.dumps(str(HERE.parents[1]))} = "deny"\n'
        '\n[permissions.benchmark.filesystem.":workspace_roots"]\n'
        '".git" = "read"\n'
        '\n[permissions.benchmark.network]\nenabled = false\n'
        '\n[shell_environment_policy]\n'
        'exclude = ["OMLX_API_KEY"]\n'
        f'set.TMPDIR = {json.dumps(str(root))}\n',
        encoding="utf-8",
    )


def codex_command(
    args: argparse.Namespace, workspace: Path, codex_home: Path, proxy: ResponsesProxy, prompt: str,
) -> list[str]:
    tail = [
        "exec", "--ephemeral", "--json", "--color", "never", "--ignore-rules",
        "-c", 'approval_policy="never"', "-C", str(workspace), prompt,
    ]
    if args.launcher == "omlx":
        return [
            args.omlx_bin, "launch", "codex", "--model", args.model,
            "--host", "127.0.0.1", "--port", str(proxy.server.server_port),
            "--api-key", "benchmark-local", "--", *tail,
        ]
    catalog = write_catalog(codex_home, args.model, args.context_window)
    overrides = {
        "model_provider": "omlx",
        "model_providers.omlx.name": "oMLX",
        "model_providers.omlx.base_url": f"{proxy.url}/v1",
        "model_providers.omlx.env_key": "OMLX_API_KEY",
        "model_catalog_json": str(catalog),
    }
    provider_args = [arg for key, value in overrides.items() for arg in ("-c", f"{key}={json.dumps(value)}")]
    return [args.codex_bin, *provider_args, "-m", args.model, *tail]


def read_events(raw: Path, destination: Path) -> list[dict]:
    events = []
    with raw.open("rb") as source, destination.open("wb") as target:
        for line in source:
            try:
                event = json.loads(line)
            except (UnicodeError, ValueError):
                continue
            if isinstance(event, dict) and isinstance(event.get("type"), str):
                target.write(line if line.endswith(b"\n") else line + b"\n")
                events.append(event)
    return events


def event_metrics(events: list[dict]) -> dict:
    tools, failed, malformed, retries = set(), set(), set(), set()
    raw_markup = False
    cli_turns = 0
    usage = None
    for index, event in enumerate(events):
        kind = event["type"]
        item = event.get("item") or {}
        item_type = item.get("type")
        identifier = item.get("id") or f"event-{index}"
        if kind == "turn.started":
            cli_turns += 1
        if kind == "turn.completed" and event.get("usage"):
            usage = event["usage"]
        if item_type in TOOL_TYPES:
            tools.add(identifier)
            if kind == "item.completed" and (
                item.get("status") == "failed"
                or item.get("error")
                or item.get("exit_code", 0) not in (0, None)
            ):
                failed.add(identifier)
        if item_type == "agent_message":
            raw_markup |= bool(MARKUP.search(item.get("text") or ""))
        if kind in {"error", "turn.failed"} or item_type == "error":
            error = event.get("error") or item.get("message") or event.get("message") or ""
            message = error.get("message", "") if isinstance(error, dict) else str(error)
            if MALFORMED.search(message):
                malformed.add(message)
            if re.search(r"retrying|reconnecting", message, re.IGNORECASE):
                retries.add(message)
    return {
        "emitted_tool_calls": len(tools),
        "malformed_tool_calls": len(malformed),
        "tool_exec_errors": len(failed),
        "raw_markup_leak": raw_markup,
        "retries": len(retries),
        "cli_turns": cli_turns,
        "usage": usage,
    }


def run_trial(args: argparse.Namespace, fixture: str) -> dict:
    prompt = PROMPTS[fixture]
    artifacts = args.output_dir / fixture
    artifacts.mkdir(parents=True, exist_ok=True)
    raw = artifacts / "stdout.log"
    timed_out = False
    launch_error = None

    with tempfile.TemporaryDirectory(prefix="mlx-codex-trial-") as directory:
        root = Path(directory).resolve()
        workspace = root / "project"
        baseline = fresh_workspace(fixture, workspace)
        home = root / "home"
        codex_home = home / ".codex"
        codex_home.mkdir(parents=True)
        write_config(codex_home, root)
        env = {
            **process_env(home),
            "CODEX_HOME": str(codex_home),
            "OMLX_API_KEY": "benchmark-local",
            "PYTHONUNBUFFERED": "1",
        }
        with ResponsesProxy(
            args.base_url, resolve_local_api_key(args.base_url) or "", args.model, args.max_turns, args.timeout,
        ) as proxy:
            command = codex_command(args, workspace, codex_home, proxy, prompt)
            started = time.monotonic()
            returncode = 127
            with raw.open("wb") as stdout, (artifacts / "stderr.log").open("wb") as stderr:
                try:
                    process = subprocess.Popen(
                        command, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                        stdout=stdout, stderr=stderr, start_new_session=True,
                    )
                except OSError as exc:
                    launch_error = str(exc)
                else:
                    try:
                        process.wait(timeout=args.timeout)
                    except subprocess.TimeoutExpired:
                        timed_out = True
                    finally:
                        stop_group(process)
                        returncode = process.wait()
            elapsed = time.monotonic() - started

        events = read_events(raw, artifacts / "events.jsonl")
        metrics = event_metrics(events)
        usage = metrics.pop("usage") or proxy.usage() or {}
        repeats = len(proxy.traces) - len({trace.request_hash for trace in proxy.traces})
        metrics["retries"] = max(metrics["retries"], repeats)
        metrics["emitted_tool_calls"] = max(
            metrics["emitted_tool_calls"], sum(len(trace.calls) for trace in proxy.traces),
        )
        metrics["malformed_tool_calls"] = max(
            metrics["malformed_tool_calls"], len(proxy.malformed_calls()),
        )
        try:
            changed = diff_lines(workspace, baseline)
        except subprocess.CalledProcessError:
            changed = None
        grade = grade_fixture(fixture, workspace, args.grade_timeout)

    (artifacts / "grade.log").write_text(grade.output, encoding="utf-8")
    inputs = usage.get("input_tokens")
    cached = usage.get("cached_input_tokens")
    record = {
        "model": args.model,
        "fixture": fixture,
        "prompt_sha256": hashlib.sha256(prompt.encode()).hexdigest(),
        "launcher": args.launcher,
        "solved": grade.passed,
        **metrics,
        "turns": len(proxy.traces),
        "turn_limit_reached": proxy.turn_limit,
        "elapsed_s": round(elapsed, 6),
        "input_tokens": inputs,
        "cached_input_tokens": cached,
        "cache_hit_ratio": cached / inputs if inputs and cached is not None else None,
        "output_tokens": usage.get("output_tokens"),
        "timeout": timed_out,
        "git_diff_lines": changed,
        "codex_exit_code": returncode,
        "launch_error": launch_error,
        "provider_errors": proxy.errors,
        "grade_exit_code": grade.returncode,
        "grade_timeout": grade.timeout,
    }
    (artifacts / "trial.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    return record


def parser() -> argparse.ArgumentParser:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--model")
    cli.add_argument("--base-url", default=os.environ.get("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cli.add_argument("--output-dir", type=Path)
    cli.add_argument("--fixture", choices=FIXTURES, action="append", dest="fixtures")
    cli.add_argument("--launcher", choices=("direct", "omlx"), default="direct")
    cli.add_argument("--codex-bin", default="codex")
    cli.add_argument("--omlx-bin", default=shutil.which("omlx") or str(Path(sys.executable).with_name("omlx")))
    cli.add_argument("--timeout", type=float, default=150)
    cli.add_argument("--grade-timeout", type=float, default=30)
    cli.add_argument("--max-turns", type=int, default=12)
    cli.add_argument("--context-window", type=int)
    cli.add_argument("--verify-only", action="store_true", help="Run starter/reference checks without using a model")
    return cli


def main() -> int:
    cli = parser()
    args = cli.parse_args()
    if not args.verify_only and (not args.model or args.output_dir is None):
        cli.error("--model and --output-dir are required for a live run")
    if min(args.timeout, args.grade_timeout, args.max_turns, 1 if args.context_window is None else args.context_window) <= 0:
        cli.error("limits must be positive")
    fixtures = tuple(dict.fromkeys(args.fixtures or FIXTURES))
    for fixture in fixtures:
        verify_fixture(fixture)
    if args.verify_only:
        print(f"Verified {len(fixtures)} starter failures and reference passes")
        return 0
    args.output_dir.mkdir(parents=True, exist_ok=True)
    records = []
    with (args.output_dir / "trials.jsonl").open("w", encoding="utf-8") as output:
        for fixture in fixtures:
            result = run_trial(args, fixture)
            records.append(result)
            output.write(json.dumps(result) + "\n")
            output.flush()
            print(f"{fixture}: {'solved' if result['solved'] else 'failed'}", file=sys.stderr)
    summary = {
        "track": "codex", "model": args.model, "launcher": args.launcher,
        "solved": sum(record["solved"] for record in records),
        "trials": len(records), "results": records,
    }
    (args.output_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return int(any(record["launch_error"] or record["turns"] == 0 for record in records))


if __name__ == "__main__":
    raise SystemExit(main())
