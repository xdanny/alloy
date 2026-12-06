#!/usr/bin/env python3
"""Build the public M5 Pro report from the local benchmark artifacts."""

from __future__ import annotations

import argparse
from collections import Counter
import itertools
import json
from pathlib import Path
import re
from statistics import median
import sys

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "results"
BASELINE = RESULTS / "m5pro-64gb-full-v1"
THINKING = RESULTS / "m5pro-64gb-coding-thinking-16k"
PUBLIC = RESULTS / "m5pro-64gb"
FIXTURES = ("py-pagination", "ts-ndjson-stream", "rs-utf8-offsets")
INKLING = "inkling-2-mini-oq4e-mtp"
OQ6E = "qwen4-35b-oq6e-mtp"
GIB = 1024**3
MIB = 1024**2
DIFFICULTIES = ("easy", "medium", "hard")
OUTCOMES = ("passed", "truncated", "wrong_answer", "runtime_error", "timeout",
            "syntax_error", "no_code")
SWEEP_CASES = (
    "mtp_off", "mtp_adaptive", "mtp_depth_2", "mtp_depth_4", "mtp", "a8_off", "a8_on",
    "a8_prefill", "ple_resident", "ple_ssd", "kv_native", "kv_affine8",
    "ane_off", "ane_on", "ane_prefill",
)
SWEEP_SETTINGS = (
    "mtp_enabled", "mtp_fixed_depth", "a8_prefill_enabled", "qwen4_ple_ssd_offload",
    "turboquant_kv_enabled", "turboquant_kv_scheme", "turboquant_kv_bits",
    "qwen35_ane_prefill_enabled",
)
SENSITIVE = re.compile(
    r"/(?:Users|home|private/var)/|192\.168\.|100\.116\.|"
    r"\b(?:\d{1,3}\.){3}\d{1,3}\b|\b(?:localhost|(?:[a-z\d][a-z\d-]*\.)+[a-z]{2,})\b|"
    r"(?<![\w:])(?:[a-f\d]{0,4}:){2,}[a-f\d]{0,4}(?![\w:])|"
    r"\b[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}\b|\b[a-f\d]{32}\b|"
    r"\b(?:resp|sess|session|call|fc)_[a-f\d-]{8,}\b|"
    r"(?:https?://|\b(?:session_id|response_id|call_ids|run_salt)\s*[\"':=])",
    re.IGNORECASE,
)
HEADLINE_START = "<!-- benchmark table start -->"
HEADLINE_END = "<!-- benchmark table end -->"


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def load_lines(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def scalars(row: dict, *names: str) -> dict:
    result = {name: row[name] for name in names}
    if any(value is not None and type(value) not in (int, float, bool) for value in result.values()):
        raise ValueError("Expected numeric, boolean or null benchmark fields")
    return result


def checked(value, choices):
    if value not in choices:
        raise ValueError(f"Unexpected value for a public benchmark field (expected one of {choices})")
    return value


def model_settings(raw: dict) -> dict:
    numeric = scalars(raw, *(key for key in SWEEP_SETTINGS if key != "turboquant_kv_scheme"))
    return {**numeric, "turboquant_kv_scheme": checked(raw["turboquant_kv_scheme"], ("turboquant", "affine8"))}


def prefill(raw: dict, sizes: tuple[int, ...]) -> dict:
    return {
        str(size): scalars(raw[str(size)], "prompt_tokens", "cached_tokens",
                        "prefill_tokens_per_second", "server_ttft_seconds")
        for size in sizes
    }


def decode(raw: list[dict]) -> dict:
    if len(raw) != 3:
        raise ValueError("Expected three decode replicates")
    replicates = []
    for row in raw:
        logs = row["mtp_log_samples"]
        replicates.append({
            **scalars(row, "decode_tokens_per_second", "completion_tokens", "reasoning_tokens"),
            "accepted": sum(log["accepted"] for log in logs),
            "drafted": sum(log["drafted"] for log in logs),
        })
    accepted = sum(row["accepted"] for row in replicates)
    drafted = sum(row["drafted"] for row in replicates)
    return {
        "replicates": replicates,
        "median_tokens_per_second": median(row["decode_tokens_per_second"] for row in replicates),
        "mtp_accepted": accepted,
        "mtp_drafted": drafted,
        "mtp_acceptance": accepted / drafted if drafted else None,
    }


def sweep(path: Path) -> dict:
    rows = {}
    for case, raw in load(path)["sweep"].items():
        checked(case, SWEEP_CASES)
        status = checked(raw["status"], ("ok", "skipped", "failed"))
        row = rows[case] = {"status": status}
        if status == "skipped":
            row["reason"] = {
                "mtp": "no compatible embedded MTP weights",
                "a8_prefill": "A8 prefill unavailable",
                "ane_prefill": "ANE prefill unavailable",
            }[case]
            continue
        row["requested"] = model_settings(raw["requested"])
        if status == "ok":
            samples = {str(sample["prompt_tokens"]): sample for sample in raw["cold_prefill"]}
            row["cold_prefill"] = prefill(samples, (2048, 8192))
            row["solo_decode"] = decode(raw["solo_decode"])
        else:
            match = re.search(
                r"HTTP (\d+): .*projected memory ([\d.]+)GB would exceed the dynamic memory ceiling ([\d.]+)GB",
                raw["error"],
            )
            if case != "ple_resident" or not match or match[1] != "507":
                raise ValueError("Unrecognized sweep failure")
            row["capacity"] = {
                "http_status": int(match[1]),
                "projected_memory_gb": float(match[2]),
                "memory_guard_gb": float(match[3]),
            }
    return rows


def serving(raw: dict, flows: dict) -> dict:
    load = raw["load"]
    residency = load["residency"]
    warm = raw["warm_prefix_cache"]
    warm_reps = [scalars(row, "cached_tokens", "server_ttft_seconds") for row in warm["warm_reps"]]
    protocol = {}
    for name in ("full_history", "previous_response_id"):
        flow = flows[name]
        passed = checked(flow["status"], ("passed", "failed")) == "passed"
        protocol[name] = {"passed": passed}
        if passed:
            protocol[name]["requests"] = len(flow["turns"])
        else:
            if not flow["error"].endswith("turn 2: Patch does not target the fixture file"):
                raise ValueError("Unrecognized protocol failure")
            protocol[name].update(requests=2, failure="patch format mismatch")
    return {
        "cold_prefill": prefill(raw["cold_prefill"], (2048, 8192, 32768)),
        "warm_prefix_cache": {
            "replicates": warm_reps,
            "hit_median_ttft_s": median(row["server_ttft_seconds"] for row in warm_reps),
            "early_mutation_miss": scalars(warm["early_mutation_control"], "cached_tokens", "server_ttft_seconds"),
        },
        "solo_decode": decode(raw["solo_decode"]),
        "concurrency": {
            n: {
                "completion_tokens": sum(row["completion_tokens"] for row in raw[f"concurrent_{n}"]["streams"]),
                **scalars(raw[f"concurrent_{n}"], "aggregate_wall_tokens_per_second"),
            }
            for n in ("2", "4")
        },
        "memory": {
            **scalars(residency, "measured_or_estimated_load_delta_bytes"),
            **scalars(load, "sampled_peak_rss_bytes", "swap_delta_bytes"),
            "ple_mode": checked(residency["ple_mode_from_admin"], (None, "resident", "ssd")),
            "ple_load_mode": checked(residency["ple_mode_from_load_log"], (None, "resident", "mmap")),
        },
        "model_settings": model_settings(raw["environment"]["model_settings"]),
        "protocol": {
            "endpoint": "/v1/responses", "flows": protocol,
            "passed": sum(flow["passed"] for flow in protocol.values()), "total": len(protocol),
        },
    }


def coding(directory: Path, thinking: str, max_tokens: int) -> tuple[dict, dict]:
    info = load(directory / "summary.json")
    rows = load_lines(directory / "problems.jsonl")
    if (info["thinking"], info["max_tokens"], info["endpoint"]) != (thinking, max_tokens, "/v1/chat/completions"):
        raise ValueError("Unexpected coding run settings")
    outcomes = Counter(checked(row["failure_category"], OUTCOMES) for row in rows)
    difficulty = {}
    for level, count in zip(DIFFICULTIES, (4, 6, 2), strict=True):
        group = [row for row in rows if row["difficulty"] == level]
        if len(group) != count:
            raise ValueError("Unexpected LiveCodeBench difficulty distribution")
        difficulty[level] = {"passed": sum(row["passed"] for row in group), "total": len(group)}
    scores = {
        (row["platform"], row["question_id"], row["prompt_sha256"]): row["passed"]
        for row in rows
    }
    if len(rows) != len(scores) or sum(scores.values()) != info["passed"]:
        raise ValueError("Unexpected LiveCodeBench run totals")
    speeds = [row["output_tokens"] / row["latency_s"] for row in rows
              if row["output_tokens"] is not None and row["latency_s"] > 0]
    return ({
        "max_tokens": max_tokens,
        "passed": sum(scores.values()),
        "total": len(rows),
        "difficulty": difficulty,
        "truncated": outcomes["truncated"],
        "length_finishes": sum(row["finish_reason"] in {"length", "max_tokens", "max_output_tokens"} for row in rows),
        "wrong_or_error": len(rows) - outcomes["passed"] - outcomes["truncated"],
        "outcomes": dict(sorted(outcomes.items())),
        "request_errors": sum(bool(row["request_error"]) for row in rows),
        "median_latency_s": median(row["latency_s"] for row in rows),
        "effective_median_tokens_per_second": median(speeds),
        "effective_peak_tokens_per_second": max(speeds),
    }, scores)


def paired(first: dict, second: dict) -> dict:
    if first.keys() != second.keys():
        raise ValueError("LiveCodeBench problem IDs and prompt hashes differ")
    wins = sum(first[key] and not second[key] for key in first)
    losses = sum(second[key] and not first[key] for key in first)
    return {"paired": len(first), "wins": wins, "losses": losses, "ties": len(first) - wins - losses}


def codex(directories: dict[str, Path]) -> dict:
    rows = {}
    for fixture in FIXTURES:
        raw = load(directories[fixture] / fixture / "trial.json")
        checked(raw["fixture"], (fixture,))
        checked(raw["launcher"], ("omlx",))
        rows[fixture] = scalars(
            raw, "solved", "elapsed_s", "turns", "emitted_tool_calls", "malformed_tool_calls",
            "raw_markup_leak", "cache_hit_ratio", "timeout", "turn_limit_reached",
            "codex_exit_code", "grade_exit_code", "git_diff_lines",
        )
    return {"solved": sum(row["solved"] for row in rows.values()), "total": len(rows), "fixtures": rows}


def build() -> dict:
    manifest = load(ROOT / "locks" / "manifest.json")
    models = {}
    scores = {"off": {}, "on": {}}
    environment = None
    for model in manifest["models"]:
        slug = model["slug"]
        base = BASELINE / slug
        raw = load(base / "serving" / "serving.json")
        run_env = raw["environment"]
        run_host = run_env["host"]
        versions = {key: run_host[key] for key in ("macos_version", "mlx_version")}
        versions["omlx_version"] = run_env["omlx_version"]
        if any(not re.fullmatch(r"\d+\.\d+\.\d+", value) for value in versions.values()):
            raise ValueError("Expected numeric triplets for the published runtime versions")
        kernels = ("attention", "lowbit", "oqh", "quant_matmul", "sparse_index")
        host = {
            "chip": checked(run_host["chip"], ("Apple M5 Pro",)),
            **scalars(run_host, "ram_bytes"),
            **versions,
            "omlx_git_sha": checked(run_host["omlx_git_sha"], (manifest["runtime"]["revision"],)),
            **scalars(run_env, "metal_cap_bytes", "model_fallback"),
            "native_kernels": [name for name in kernels if run_env["native_kernel_status"][name]["available"]],
        }
        if environment is not None and environment != host:
            raise ValueError("Track A host or runtime differs between models")
        environment = host
        row = models[slug] = {
            "checkpoint": {"repo": model["repo"], "revision": model["revision"], "size_gib": model["size_gib"]},
            "serving": serving(raw, load(base / "serving" / "protocol.json")["flows"]),
            "coding": {},
            "codex_baseline": codex(dict.fromkeys(FIXTURES, base / "codex")),
            "sweep": sweep(RESULTS / "sweep" / f"{slug}.json"),
        }
        for mode, directory, cap in (("off", base, 1024), ("on", THINKING / slug, 16384)):
            row["coding"][mode], scores[mode][slug] = coding(directory / "coding", mode, cap)
    tuned_dir = RESULTS / "m5pro-64gb-inkling-budget2k"
    tuned = codex(dict(zip(FIXTURES, (tuned_dir, tuned_dir, tuned_dir.with_name(tuned_dir.name + "-rust")), strict=True)))
    return {
        "schema_version": 1,
        "environment": environment,
        "settings": {
            "serving_memory_guard_gb": models[OQ6E]["sweep"]["ple_resident"]["capacity"]["memory_guard_gb"],
            "codex_launcher": "omlx", "codex_timeout_s": 180, "codex_max_requests": 12,
            "coding_endpoint": "/v1/chat/completions", "coding_temperature": 0,
            "coding_thinking_on_request_timeout_s": 480,
        },
        "models": models,
        "coding_pairs": {
            mode: [{"first_model": first, "second_model": second, **paired(group[first], group[second])}
                   for first, second in itertools.combinations(group, 2)]
            for mode, group in scores.items()
        },
        "coding_on_vs_off": {slug: paired(scores["on"][slug], scores["off"][slug]) for slug in models},
        # The per-turn budget was set on the server for these recorded trials.
        "inkling_codex_tuned": {"model": INKLING, "thinking_budget_tokens": 2048, **tuned},
    }


def table(columns: tuple[str, ...], rows) -> str:
    return "\n".join(
        "| " + " | ".join(str(cell) for cell in row) + " |"
        for row in itertools.chain((columns, ("---",) * len(columns)), rows)
    )


def ratio(data: dict, numerator: str = "passed") -> str:
    return f"{data[numerator]}/{data['total']}"


def prefill_cell(data: dict, size: int) -> str:
    row = data[str(size)]
    return f"{row['prefill_tokens_per_second']:,.0f} / {row['server_ttft_seconds']:.2f}"


def acceptance(data: dict) -> str:
    fraction = data["mtp_acceptance"]
    return "—" if fraction is None else f"{fraction:.1%} ({data['mtp_accepted']}/{data['mtp_drafted']})"


def headline(report: dict) -> str:
    verdicts = {
        OQ6E: "Best overall on 64 GiB",
        "qwen4-35b-oq4e-mtp": "Fastest everyday edits",
        "qwen4-35b-unsloth-4bit": "3/3 with no MTP head",
        INKLING: "Compact reasoning pick",
        "qwen3.5-35b-optiq-4bit": "Fastest solo decode",
    }
    rows = []
    for slug, model in report["models"].items():
        serving = model["serving"]
        rows.append((
            f"`{slug}`", f"{model['checkpoint']['size_gib']:.2f} / "
            f"{serving['memory']['measured_or_estimated_load_delta_bytes'] / GIB:.2f}",
            f"{serving['solo_decode']['median_tokens_per_second']:.2f}",
            f"{serving['cold_prefill']['32768']['prefill_tokens_per_second']:,.0f}",
            f"{serving['warm_prefix_cache']['hit_median_ttft_s']:.2f}",
            ratio(model["coding"]["on"]), ratio(model["codex_baseline"], "solved"), verdicts[slug],
        ))
    return table(("Checkpoint", "Disk / RAM (GiB)", "Decode (tok/s)", "32K prefill (tok/s)",
                  "Warm 8K TTFT (s)", "LCB 16K", "Codex", "Verdict"), rows)


def serving_tables(models: dict) -> str:
    rows = []
    memory = []
    for slug, model in models.items():
        data = model["serving"]
        warm = data["warm_prefix_cache"]
        solo = data["solo_decode"]
        rows.append((
            slug, *(prefill_cell(data["cold_prefill"], size) for size in (2048, 8192, 32768)),
            f"{warm['hit_median_ttft_s']:.2f} / {warm['early_mutation_miss']['server_ttft_seconds']:.2f}",
            f"{solo['median_tokens_per_second']:.2f}", acceptance(solo),
            *(f"{data['concurrency'][n]['aggregate_wall_tokens_per_second']:.2f}" for n in ("2", "4")),
            ratio(data["protocol"]),
        ))
        mem = data["memory"]
        memory.append((
            slug, f"{mem['measured_or_estimated_load_delta_bytes'] / GIB:.2f}",
            f"{mem['sampled_peak_rss_bytes'] / GIB:.2f}", f"{mem['swap_delta_bytes'] / MIB:+.0f}",
            mem["ple_load_mode"] or "—",
        ))
    return "\n\n".join((
        table(("Model", "2K cold", "8K cold", "32K cold", "Warm hit / miss (s)", "Solo tok/s",
               "MTP acceptance", "2× wall tok/s", "4× wall tok/s", "Smoke"), rows),
        table(("Model", "Load delta (GiB)", "Sampled peak RSS (GiB)", "Swap delta (MiB)", "PLE mode"), memory),
    ))


def coding_cell(row: dict) -> str:
    levels = "/".join(str(row["difficulty"][level]["passed"]) for level in DIFFICULTIES)
    return (f"{ratio(row)} ({levels}) · {row['truncated']} / {row['wrong_or_error']} · "
            f"{row['median_latency_s']:.2f}")


def coding_tables(report: dict) -> str:
    models = report["models"]
    rows = []
    for slug, model in models.items():
        off, on = model["coding"]["off"], model["coding"]["on"]
        rows.append((slug, coding_cell(off), coding_cell(on),
                     f"{on['effective_median_tokens_per_second']:.2f} / {on['effective_peak_tokens_per_second']:.2f}"))
    paired_rows = [
        (mode, row["first_model"], row["second_model"], row["wins"], row["losses"], row["ties"])
        for mode, pairs in report["coding_pairs"].items() for row in pairs
    ]
    paired_rows.extend(
        ("on vs off", slug, slug, row["wins"], row["losses"], row["ties"])
        for slug, row in report["coding_on_vs_off"].items()
    )
    return "\n\n".join((
        table(("Model", "Off · 1,024", "On · 16,384", "16K effective tok/s median / peak"), rows),
        "Paired outcomes count problems passed by only the first model (wins), only the second "
        "(losses), and by both or neither (ties). Each comparison uses all 12 prompts.",
        table(("Mode", "First model", "Second model", "Wins", "Losses", "Ties"), paired_rows),
    ))


def codex_table(runs: dict) -> str:
    rows = []
    for label, run in runs.items():
        for fixture, row in run["fixtures"].items():
            cache = "—" if row["cache_hit_ratio"] is None else f"{row['cache_hit_ratio']:.1%}"
            rows.append((
                f"{label} ({ratio(run, 'solved')})", fixture, "Pass" if row["solved"] else "Fail",
                f"{row['elapsed_s']:.1f}", row["turns"], row["emitted_tool_calls"],
                row["malformed_tool_calls"], int(row["raw_markup_leak"]), cache,
                "Yes" if row["turn_limit_reached"] else "—", "Yes" if row["timeout"] else "—",
                row["codex_exit_code"], row["git_diff_lines"],
            ))
    return table(("Model", "Fixture", "Grader", "Seconds", "Requests", "Tools", "Malformed",
                  "Markup", "Cache hit", "Request cap", "Timeout", "CLI exit", "Diff lines"), rows)


def sweep_tables(models: dict) -> str:
    sections = []
    for slug, model in models.items():
        rows = []
        for name, case in model["sweep"].items():
            if case["status"] == "ok":
                solo = case["solo_decode"]
                rows.append((
                    name, f"{solo['median_tokens_per_second']:.2f}", acceptance(solo),
                    prefill_cell(case["cold_prefill"], 2048), prefill_cell(case["cold_prefill"], 8192), "—",
                ))
                continue
            note = case.get("reason")
            if capacity := case.get("capacity"):
                note = (f"HTTP {capacity['http_status']} · {capacity['projected_memory_gb']:.2f} GB > "
                        f"{capacity['memory_guard_gb']:.2f} GB guard")
            rows.append((name, "—", "—", "—", "—", note))
        sections.extend((f"### {slug}", table(("Setting", "Median decode tok/s", "MTP acceptance",
                                              "2K cold", "8K cold", "Capacity or availability"), rows)))
    return "\n\n".join(sections)


def markdown(report: dict) -> str:
    models = report["models"]
    env = report["environment"]
    settings = report["settings"]
    tuned = report["inkling_codex_tuned"]
    baseline_inkling = models[INKLING]["codex_baseline"]
    inkling_decode = models[INKLING]["serving"]["solo_decode"]["replicates"]
    reasoning = median(row["reasoning_tokens"] for row in inkling_decode)
    completion = median(row["completion_tokens"] for row in inkling_decode)
    baseline_runs = {slug: model["codex_baseline"] for slug, model in models.items()}
    baseline_trials = [row for run in baseline_runs.values() for row in run["fixtures"].values()]
    malformed = sum(row["malformed_tool_calls"] for row in baseline_trials)
    markup = sum(row["raw_markup_leak"] for row in baseline_trials)
    budget_runs = {f"{INKLING}, budgeted": tuned}
    return f"""# Apple M5 Pro benchmark results

{env['chip']} with {env['ram_bytes'] / GIB:.0f} GiB unified memory · macOS {env['macos_version']} · oMLX `{env['omlx_git_sha'][:7]}` · MLX {env['mlx_version']}. The oMLX guard was {settings['serving_memory_guard_gb']:.0f} GB and the reported Metal cap was {env['metal_cap_bytes'] / GIB:.2f} GiB.

{headline(report)}

RAM is the measured or estimated load delta. The Codex column uses external grader results from the baseline.

## Track A · Serving

Cold prefill cells show tok/s / server time to first token (TTFT) in seconds. Each length used one request after model load with zero cached prompt tokens. macOS file cache state was uncontrolled. The warm hit is the median of three repeats and the miss changes the prompt near the start. Concurrency is total completion tokens divided by wall time from earliest request start to latest finish for every model, including queueing and prefill.

{serving_tables(models)}

Solo decode uses three 128-token runs. MTP acceptance pools accepted / drafted tokens. Inkling ignored `enable_thinking: false` and spent a median of {reasoning} of {completion} output tokens on reasoning in solo decode. Disable its reasoning with `reasoning_effort: "none"` and verify token usage in a fresh run. The `/v1/responses` smoke checks two tool rounds using full history and continuation. Qwen3.5 failed both flows at the patch-format check.

## Track B · LiveCodeBench Lite

Each setting uses the same 12 Python problems and greedy sampling. Each mode cell shows passes (easy/medium/hard passes out of 4/6/2), then truncated / wrong or error outcomes, then median latency in seconds. The JSON distinguishes grader-truncated responses from all length finishes. One problem moves the score by 8.3 percentage points. The larger thinking run also raises the token cap, and hitting the cap establishes budget exhaustion. Inkling's off request did not disable reasoning. Effective tok/s divides reported output tokens by end-to-end response latency per problem, including prefill and reasoning.

{coding_tables(report)}

## Track C · Codex CLI

Baseline via `omlx launch codex -- exec` on `/v1/responses`. The external grader scored each workspace after up to {settings['codex_max_requests']} requests or {settings['codex_timeout_s']} seconds. Both 3/3 models hit the 12-request cap on Rust and Codex exited with code 1. Their Rust worktrees passed the external grader. The detector counted {malformed} malformed tool calls and {markup} raw markup leaks in {len(baseline_trials)} trials. That observation covers this endpoint and these fixtures.

{codex_table(baseline_runs)}

### Inkling budget comparison

A separate run set `thinking_budget_tokens={tuned['thinking_budget_tokens']}` per turn. Its score moved from {ratio(baseline_inkling, 'solved')} to {ratio(tuned, 'solved')}. The Rust timeout left {tuned['fixtures']['rs-utf8-offsets']['git_diff_lines']} added or deleted lines.

{codex_table(budget_runs)}

## Optimization sweep

Median decode uses three replicates per successful setting. Acceptance is total accepted divided by total drafted. The 2K and 8K prefill cells show tok/s / seconds to first token for one request at each length, run from shortest to longest.

{sweep_tables(models)}
"""


def scan(path: Path, content: str) -> None:
    if SENSITIVE.search(content):
        raise ValueError(f"Private identifier or address in {path.name}")


def check() -> None:
    if PUBLIC.is_symlink():
        raise ValueError("Public results directory is a symlink")
    for path in PUBLIC.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Symlink in public results: {path.name}")
        if path.is_file():
            scan(path, path.read_text(encoding="utf-8"))
    report = load(PUBLIC / "summary.json")
    if (PUBLIC / "SUMMARY.md").read_text(encoding="utf-8") != markdown(report):
        raise ValueError("SUMMARY.md differs from summary.json. Regenerate the export.")
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    expected = f"{HEADLINE_START}\n{headline(report)}\n{HEADLINE_END}"
    if expected not in readme:
        raise ValueError("The README comparison table differs from summary.json.")


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--check", action="store_true", help="Scan and verify the checked-in export without raw data")
    args = cli.parse_args()
    try:
        if args.check:
            check()
        else:
            report = build()
            files = {"summary.json": json.dumps(report, indent=2, allow_nan=False) + "\n",
                     "SUMMARY.md": markdown(report)}
            for name, content in files.items():
                scan(Path(name), content)
            if PUBLIC.is_symlink() or any((PUBLIC / name).is_symlink() for name in files):
                raise ValueError("Refusing to overwrite public result symlinks")
            PUBLIC.mkdir(exist_ok=True)
            for name, content in files.items():
                (PUBLIC / name).write_text(content, encoding="utf-8")
    except (OSError, KeyError, TypeError, ValueError) as exc:
        print(f"export_results: {exc}", file=sys.stderr)
        return 1
    print("Public results verified." if args.check else "Wrote results/m5pro-64gb/summary.json and SUMMARY.md.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
