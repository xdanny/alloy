#!/usr/bin/env python3
"""Run the frozen LiveCodeBench Lite selection against an oMLX model."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import statistics
import sys
import time
import urllib.request
from collections import Counter
from dataclasses import asdict
from pathlib import Path

if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from alloy.cli import resolve_local_api_key
from bench.coding.dataset import CACHE_DIR, DATASET, FILENAME, REVISION, load_selection
from bench.coding.grader import Grade, extract_code, grade, test_cases

ENDPOINTS = ("chat/completions", "responses")
TRUNCATION = {"length", "max_tokens", "max_output_tokens"}


def api_root(base_url: str) -> str:
    root = base_url.rstrip("/")
    return root if root.endswith("/v1") else f"{root}/v1"


def build_prompt(problem: dict) -> str:
    prompt = (
        "Solve the following competitive programming problem in Python 3. "
        "Return a single fenced Python code block containing the complete solution.\n\n"
        f"{problem['question_content'].strip()}\n\n"
    )
    if starter := problem["starter_code"].rstrip():
        return prompt + (
            "Use the following starter code. Implement its class and method signature.\n\n"
            f"```python\n{starter}\n```\n"
        )
    return prompt + "Read from standard input and write the answer to standard output.\n"


def request_payload(
    endpoint: str, model: str, prompt: str, thinking: str, max_tokens: int,
) -> dict:
    payload = {
        "model": model,
        "temperature": 0.0,
        "top_p": 1.0,
        "seed": 0,
        "stream": False,
        "chat_template_kwargs": {"enable_thinking": thinking == "on"},
    }
    if endpoint == "chat/completions":
        payload.update(messages=[{"role": "user", "content": prompt}], max_tokens=max_tokens)
    else:
        payload.update(input=prompt, max_output_tokens=max_tokens, store=False)
    return payload


def parse_completion(endpoint: str, response: dict) -> tuple[str, str | None, int | None]:
    usage = response.get("usage") or {}
    if endpoint == "chat/completions":
        choice = response["choices"][0]
        return choice["message"].get("content") or "", choice["finish_reason"], usage.get("completion_tokens")
    content = "\n".join(
        item["text"]
        for message in response["output"] if message["type"] == "message"
        for item in message["content"] if item["type"] == "output_text"
    )
    status = response["status"]
    reason = {"completed": "stop"}.get(status, status)
    if status == "incomplete":
        reason = (response.get("incomplete_details") or {}).get("reason") or status
    return content, reason, usage.get("output_tokens")


def complete(args: argparse.Namespace, prompt: str) -> tuple[str, str | None, int | None]:
    payload = request_payload(args.endpoint, args.model, prompt, args.thinking, args.max_tokens)
    headers = {"Content-Type": "application/json"}
    if api_key := resolve_local_api_key(args.base_url):
        headers["Authorization"] = f"Bearer {api_key}"
    request = urllib.request.Request(
        f"{api_root(args.base_url)}/{args.endpoint}",
        data=json.dumps(payload).encode(),
        headers=headers,
    )
    with urllib.request.urlopen(request, timeout=args.request_timeout) as response:
        return parse_completion(args.endpoint, json.load(response))


def run(args: argparse.Namespace) -> dict:
    problems = load_selection(args.cache_dir)[:args.limit]
    args.output_dir.mkdir(parents=True, exist_ok=True)
    records = []
    with (args.output_dir / "problems.jsonl").open("w", encoding="utf-8") as output:
        for problem in problems:
            prompt = build_prompt(problem)
            started = time.monotonic()
            error = None
            is_timeout = False
            try:
                content, reason, tokens = complete(args, prompt)
            except (OSError, ValueError, KeyError, TypeError, IndexError) as exc:
                content, reason, tokens = "", None, None
                error = f"{type(exc).__name__}: {exc}"
                is_timeout = isinstance(exc, TimeoutError) or isinstance(
                    getattr(exc, "reason", None), TimeoutError,
                )
            latency = time.monotonic() - started
            code = extract_code(content)
            if error:
                _, cases = test_cases(problem)
                outcome = Grade("timeout" if is_timeout else "runtime_error", 0, len(cases), 0)
            else:
                outcome = grade(
                    problem, code, case_timeout=args.case_timeout, problem_timeout=args.problem_timeout,
                    memory_mib=args.memory_mib, truncated=reason in TRUNCATION,
                )
            record = {
                "model": args.model,
                "question_id": problem["question_id"],
                "platform": problem["platform"],
                "title": problem["question_title"],
                "difficulty": problem["difficulty"],
                "test_type": "functional" if problem["starter_code"] else "stdin",
                "prompt_sha256": hashlib.sha256(prompt.encode()).hexdigest(),
                "passed": outcome.passed,
                **asdict(outcome),
                "latency_s": round(latency, 6),
                "output_tokens": tokens,
                "finish_reason": reason,
                "request_error": error,
                "completion": content,
                "code": code,
            }
            output.write(json.dumps(record, ensure_ascii=False) + "\n")
            output.flush()
            records.append(record)
            print(f"{record['platform']}:{record['question_id']} {outcome.failure_category}", file=sys.stderr)

    summary = {
        "track": "coding",
        "model": args.model,
        "dataset": DATASET,
        "revision": REVISION,
        "file": FILENAME,
        "endpoint": f"/v1/{args.endpoint}",
        "thinking": args.thinking,
        "max_tokens": args.max_tokens,
        "sample_size": len(records),
        "passed": sum(record["passed"] for record in records),
        "pass_at_1": sum(record["passed"] for record in records) / len(records),
        "failure_categories": dict(Counter(record["failure_category"] for record in records)),
        "request_errors": sum(record["request_error"] is not None for record in records),
        "median_latency_s": statistics.median(record["latency_s"] for record in records),
        "paired_ids_mode": args.paired_ids_mode,
        "paired_problems": [
            {key: record[key] for key in ("platform", "question_id", "prompt_sha256", "passed", "request_error")}
            for record in records
        ],
    }
    (args.output_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return summary


def parser() -> argparse.ArgumentParser:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--model", required=True)
    cli.add_argument("--base-url", default=os.environ.get("OMLX_BASE_URL", "http://127.0.0.1:8000"))
    cli.add_argument("--endpoint", choices=ENDPOINTS, type=lambda s: s.removeprefix("/v1/"), default=ENDPOINTS[0])
    cli.add_argument("--thinking", choices=("off", "on"), default="off")
    cli.add_argument("--max-tokens", type=int, help="Defaults to 1024 (off) or 16384 (on)")
    cli.add_argument("--request-timeout", type=float, default=480)
    cli.add_argument("--case-timeout", type=float, default=5)
    cli.add_argument("--problem-timeout", type=float, default=35)
    cli.add_argument("--memory-mib", type=int, default=384)
    cli.add_argument("--limit", type=int, choices=range(1, 13), default=12)
    cli.add_argument("--cache-dir", type=Path, default=CACHE_DIR)
    cli.add_argument("--output-dir", required=True, type=Path)
    cli.add_argument("--paired-ids-mode", nargs="?", const="frozen IDs and prompt hashes")
    return cli


def main() -> int:
    cli = parser()
    args = cli.parse_args()
    if args.max_tokens is None:
        args.max_tokens = 16384 if args.thinking == "on" else 1024
    if min(args.max_tokens, args.request_timeout, args.case_timeout, args.problem_timeout, args.memory_mib) <= 0:
        cli.error("token, memory, and timeout limits must be positive")
    summary = run(args)
    return int(summary["request_errors"] > 0)


if __name__ == "__main__":
    raise SystemExit(main())
