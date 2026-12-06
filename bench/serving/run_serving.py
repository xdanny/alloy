"""Track A serving measurements against the pinned oMLX server."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime, timezone
from importlib import metadata
from itertools import takewhile
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
from threading import Barrier, Event, Thread
from time import monotonic, perf_counter, sleep
from urllib.parse import urlsplit
from uuid import uuid4

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from bench.serving.api import APIError, Client
from bench.serving.corpus import TARGET_LENGTHS, corpus_manifest, exact_prompt, messages_for

ROOT = Path(__file__).resolve().parents[2]
THINKING_OFF = {"enable_thinking": False}
MTP_LINE = re.compile(
    r"MTP\[(?P<uid>[^]]+)\] finish=(?P<finish>\S+) tokens=(?P<tokens>\d+) "
    r"cycles=(?P<cycles>\d+) tok/cycle=[\d.]+ accept=(?P<accepted>\d+)/(?P<drafted>\d+)"
)


def command(*args: str) -> str | None:
    try:
        return subprocess.check_output(args, timeout=5, stderr=subprocess.DEVNULL, text=True).strip()
    except (OSError, subprocess.SubprocessError):
        return None


def number(value: str | None) -> int | None:
    return int(value) if value and value.isdecimal() else None


def installed_runtime() -> dict:
    try:
        dist = metadata.distribution("omlx")
        origin = json.loads(dist.read_text("direct_url.json") or "{}")
    except metadata.PackageNotFoundError:
        origin = {}
    revision = origin.get("vcs_info", {}).get("commit_id")
    provenance = "distribution metadata" if revision else None
    build_path = Path(sys.prefix) / ".omlx-build.json"
    if not revision and build_path.is_file():
        revision = json.loads(build_path.read_text())["revision"]
        provenance = "install verification record"
    if not revision and origin.get("dir_info", {}).get("editable"):
        from urllib.parse import unquote
        source = unquote(urlsplit(origin["url"]).path)
        revision = command("git", "-C", source, "rev-parse", "HEAD")
        provenance = "editable checkout HEAD"
    try:
        mlx = metadata.version("mlx")
    except metadata.PackageNotFoundError:
        mlx = None
    return {"mlx_version": mlx, "omlx_git_sha": revision, "revision_source": provenance}


def swap_used_bytes() -> int | None:
    swap = command("sysctl", "-n", "vm.swapusage") or ""
    if match := re.search(r"used\s*=\s*([\d.]+)([KMGT])", swap):
        return int(float(match[1]) * 1024 ** ("KMGT".index(match[2]) + 1))
    return None


def rss_bytes(pid: int | None) -> int | None:
    value = number(command("ps", "-o", "rss=", "-p", str(pid))) if pid else None
    return value * 1024 if value is not None else None


@contextmanager
def sample_rss(pid: int | None):
    samples = []

    def collect():
        if (reading := rss_bytes(pid)) is not None:
            samples.append(reading)

    stop = Event()

    def loop():
        while not stop.wait(0.25):
            collect()

    worker = Thread(target=loop, daemon=True)
    if pid:
        collect()
        worker.start()
    try:
        yield samples
    finally:
        if pid:
            stop.set()
            worker.join()
            collect()


def find_model(entries: list, slug: str) -> dict:
    for entry in entries:
        if entry["id"] == slug:
            return entry
    raise ValueError(f"{slug} is absent from the model registry; use its exact slug")


def residency(entry: dict, load_logs: str | None = None) -> dict:
    settings = entry.get("settings", {})
    supports_ple = entry.get("qwen4_ple_ssd_offload_supported")
    forced = entry.get("qwen4_ple_ssd_offload_forced")
    requested = settings.get("qwen4_ple_ssd_offload")
    mode = None
    if entry.get("loaded") and supports_ple:
        mode = "ssd" if requested or forced else "resident"
    reported = re.findall(r"Qwen4-Exp PLE mode for .*: (mmap|resident)\b", load_logs or "")
    return {
        "loaded": entry.get("loaded"), "engine_type": entry.get("engine_type"),
        "ple_mode_from_load_log": reported[-1] if reported else None,
        "resident_estimate_bytes": entry.get("estimated_size"),
        "measured_or_estimated_load_delta_bytes": entry.get("actual_size"),
        "ple_mode_from_admin": mode, "ple_offload_requested": requested,
        "ple_offload_forced": forced, "ple_resident_estimate_bytes": entry.get("qwen4_ple_resident_bytes"),
        "ple_mmap_estimate_bytes": entry.get("qwen4_ple_mmap_bytes"),
    }


def parse_mtp(logs: str) -> list[dict]:
    metrics = []
    for match in MTP_LINE.finditer(logs):
        sample = match.groupdict()
        for key in ("tokens", "cycles", "accepted", "drafted"):
            sample[key] = int(sample[key])
        sample["acceptance_rate"] = sample["accepted"] / sample["drafted"] if sample["drafted"] else None
        metrics.append(sample)
    return metrics


def chat_metrics(events, model: str, started: float, *, clock=perf_counter) -> dict:
    first_visible = finished = None
    finish_reason = usage = None
    done = False
    for _, payload in events:
        received = clock()
        if payload is None:
            done = True
            continue
        if error := payload.get("error"):
            raise ValueError(f"Chat stream returned an error: {error}")
        if payload.get("model") not in (None, model):
            raise ValueError(f"Unexpected streamed model {payload['model']}")
        for choice in payload.get("choices", []):
            if choice.get("delta", {}).get("content"):
                if first_visible is None:
                    first_visible = received
            if reason := choice.get("finish_reason"):
                finish_reason = reason
                finished = received
        if payload.get("usage") is not None:
            usage = payload["usage"]
    if not done or usage is None or finish_reason is None:
        raise ValueError("Chat stream ended without finish reason, usage, or [DONE]")
    prompt_tokens = usage["prompt_tokens"]
    cached_tokens = usage.get("prompt_tokens_details", {}).get("cached_tokens")
    return {
        "prompt_tokens": prompt_tokens, "cached_tokens": cached_tokens,
        "cache_hit_ratio": cached_tokens / prompt_tokens if cached_tokens is not None and prompt_tokens else None,
        "completion_tokens": usage["completion_tokens"],
        "reasoning_tokens": usage.get("completion_tokens_details", {}).get("reasoning_tokens"),
        "finish_reason": finish_reason,
        "server_ttft_seconds": usage.get("time_to_first_token"),
        "server_first_visible_seconds": usage.get("time_to_first_visible_token"),
        "client_first_visible_seconds": first_visible - started if first_visible is not None else None,
        "prefill_seconds": usage.get("prompt_eval_duration"),
        "prefill_tokens_per_second": usage.get("prompt_tokens_per_second"),
        "decode_seconds": usage.get("generation_duration"),
        "decode_tokens_per_second": usage.get("generation_tokens_per_second"),
        "request_wall_seconds": clock() - started,
        "mtp_usage": {key: value for key, value in usage.items() if "mtp" in key.lower()},
        "_first_visible_at": first_visible, "_finished_at": finished,
        "_started_at": started,
    }


def common_prefix_length(left: list[int], right: list[int]) -> int:
    return sum(1 for _ in takewhile(lambda pair: pair[0] == pair[1], zip(left, right)))


def public_metrics(sample: dict) -> dict:
    return {key: value for key, value in sample.items() if not key.startswith("_")}


class Benchmark:
    def __init__(self, client: Client, model: str):
        self.client = client
        self.model = model
        self.nonce = uuid4().hex
        self.admin_error = None
        host = urlsplit(client.base_url).hostname
        self.local = host in {"127.0.0.1", "localhost", "::1"}
        health = client.json("/health")
        self.pid = health.get("pid") if self.local else None
        self.status = client.json("/api/status")
        self.global_settings = None
        try:
            self.registry(admin=True)
            self.global_settings = client.json("/admin/api/global-settings")
            self.admin = True
        except APIError as exc:
            if exc.status not in (401, 403, 404):
                raise
            self.admin_error = str(exc)
            self.admin = False
        self.initial_model = self.registry()
        if self.global_settings and self.global_settings["model"].get("model_fallback"):
            raise ValueError("Set model.model_fallback=false with scripts/configure-models.py")

    def registry(self, *, admin: bool | None = None) -> dict:
        if admin is None:
            admin = self.admin
        path = "/admin/api/models" if admin else "/v1/models/status"
        return find_model(self.client.json(path)["models"], self.model)

    def update(self, settings: dict) -> None:
        self.client.json(self.client.admin_model(self.model, "settings"), settings, method="PUT")

    def unload(self) -> None:
        entry = self.registry()
        if entry.get("is_loading"):
            raise ValueError(f"{self.model} is already loading")
        if entry["loaded"]:
            active = self.client.json("/api/status")
            if active.get("active_requests") or active.get("waiting_requests"):
                raise ValueError("Run on an idle oMLX server before unloading the model")
            self.client.json(self.client.admin_model(self.model, "unload"), method="POST")
            deadline = monotonic() + 15.0
            while self.registry()["loaded"]:
                if monotonic() >= deadline:
                    raise ValueError(f"{self.model} is still unloading")
                sleep(0.25)

    def environment(self) -> dict:
        local = None
        if self.local:
            local = {
                "chip": command("sysctl", "-n", "machdep.cpu.brand_string"),
                "ram_bytes": number(command("sysctl", "-n", "hw.memsize")),
                "macos_version": platform.mac_ver()[0] or None,
                "architecture": platform.machine(),
                **installed_runtime(),
            }
        global_settings = self.global_settings or {}
        lock = json.loads((ROOT / "locks/manifest.json").read_text())
        model_lock = next((item for item in lock["models"] if item["slug"] == self.model), None)
        return {
            "host": local, "omlx_version": self.status.get("version"),
            "native_kernel_status": self.status.get("custom_kernels"),
            "expected_omlx_git_sha": lock["runtime"]["revision"], "model_lock": model_lock,
            "metal_cap_bytes": global_settings.get("system", {}).get("iogpu_wired_limit_bytes"),
            "model_settings": self.initial_model.get("settings"),
            "cache_settings": global_settings.get("cache"),
            "model_fallback": global_settings.get("model", {}).get("model_fallback"),
            "admin_access_error": self.admin_error,
        }

    def load(self) -> dict:
        previously_loaded = self.registry().get("loaded")
        if self.admin:
            self.unload()
        log_before = self.log_snapshot()
        before = rss_bytes(self.pid)
        swap_before = swap_used_bytes() if self.local else None
        with sample_rss(self.pid) as samples:
            started = perf_counter()
            if self.admin:
                self.client.json(self.client.admin_model(self.model, "load"), method="POST")
            else:
                self.tokens(messages_for("", self.nonce))
            elapsed = perf_counter() - started
        swap_after = swap_used_bytes() if self.local else None
        entry = self.registry()
        if not entry.get("loaded"):
            raise ValueError(f"{self.model} is not resident after load")
        return {
            "seconds": elapsed, "measurement": "admin_load" if self.admin else "tokenize_including_possible_load",
            "previously_loaded": previously_loaded,
            "memory_source": "local macOS process RSS and system swap" if self.pid else "oMLX model registry",
            "rss_before_bytes": before, "rss_after_bytes": samples[-1] if samples else None,
            "sampled_peak_rss_bytes": max(samples, default=None),
            "rss_delta_bytes": samples[-1] - before if samples and before is not None else None,
            "swap_delta_bytes": swap_after - swap_before if swap_before is not None and swap_after is not None else None,
            "residency": residency(entry, self.logs_since(log_before)), "model_settings": entry.get("settings"),
        }

    def tokens(self, messages: list[dict], *, add_generation_prompt: bool = True) -> list[int]:
        value = self.client.json("/v1/tokenize", {
            "model": self.model, "messages": messages, "chat_template_kwargs": THINKING_OFF,
            "add_generation_prompt": add_generation_prompt,
        })
        if len(value["tokens"]) != value["count"]:
            raise ValueError("Tokenize endpoint returned inconsistent native token IDs and count")
        return value["tokens"]

    def exact(self, target: int, salt: str) -> list[dict]:
        return exact_prompt(target, f"{self.nonce}-{salt}", lambda messages: len(self.tokens(messages)))

    def log_snapshot(self) -> dict | None:
        if self.admin:
            return self.client.json("/admin/api/logs?lines=200")
        return None

    def logs_since(self, before: dict | None) -> str | None:
        if before is None:
            return None
        after = self.log_snapshot()
        lines = after["total_lines"] - before["total_lines"]
        tail = after["logs"].splitlines()
        if after["log_file"] != before["log_file"] or not 0 <= lines <= len(tail):
            return None
        return "\n".join(tail[-lines:]) if lines else ""

    def mtp_since(self, before: dict | None) -> list[dict] | None:
        logs = self.logs_since(before)
        return parse_mtp(logs) if logs is not None else None

    def infer(self, messages: list[dict], expected: int, output: int, barrier: Barrier | None = None) -> dict:
        request = {
            "model": self.model, "messages": messages, "max_tokens": output, "ignore_eos": True,
            "temperature": 0, "chat_template_kwargs": THINKING_OFF, "specprefill": False,
            "stream": True, "stream_options": {"include_usage": True},
        }
        if barrier is not None:
            barrier.wait(timeout=15)
        started = perf_counter()
        metrics = chat_metrics(self.client.events("/v1/chat/completions", request), self.model, started)
        if metrics["prompt_tokens"] != expected:
            raise ValueError(f"Expected {expected} prompt tokens, server used {metrics['prompt_tokens']}")
        if metrics["completion_tokens"] != output:
            raise ValueError(f"Expected {output} generated tokens, server used {metrics['completion_tokens']}")
        return metrics

    def cold(self, lengths: tuple[int, ...], label: str) -> list[dict]:
        return [
            public_metrics(self.infer(self.exact(target, f"{label}-cold-{target}"), target, 1))
            for target in lengths
        ]

    def warm(self) -> dict:
        base = exact_prompt(
            8192, f"{self.nonce}-warm",
            lambda messages: len(self.tokens(messages, add_generation_prompt=False)),
        )
        assistant = {"role": "assistant", "tool_calls": [
            {"id": "call_warm", "type": "function",
             "function": {"name": "read_file", "arguments": '{"path":"jobs/status.py"}'}},
        ]}

        def append_result(prefix, value):
            return [*prefix, assistant, {"role": "tool", "tool_call_id": "call_warm", "content": value}]

        prime = append_result(base, "Snapshot. Result pending.")
        prime_tokens = self.tokens(prime)
        priming = public_metrics(self.infer(prime, len(prime_tokens), 1))
        hits = []
        for result in ("Found 10 jobs.", "Found 20 jobs.", "Found 30 jobs."):
            messages = append_result(base, result)
            tokens = self.tokens(messages)
            hits.append({
                "shared_prefix_tokens_with_prime": common_prefix_length(prime_tokens, tokens),
                **public_metrics(self.infer(messages, len(tokens), 1)),
            })
        control = [{**base[0], "content": f"Different task {self.nonce}."}, *base[1:]]
        miss = append_result(control, "Found 10 jobs.")
        tokens = self.tokens(miss)
        return {
            "base_chat_prompt_tokens": 8192, "prime": priming, "warm_reps": hits,
            "early_mutation_control": {
                "shared_prefix_tokens_with_prime": common_prefix_length(prime_tokens, tokens),
                **public_metrics(self.infer(miss, len(tokens), 1)),
            },
        }

    def decode(self, reps: int, label: str) -> list[dict]:
        results = []
        for rep in range(reps):
            messages = self.exact(2048, f"{label}-decode-{rep}")
            before = self.log_snapshot()
            metric = public_metrics(self.infer(messages, 2048, 128))
            results.append({**metric, "mtp_log_samples": self.mtp_since(before)})
        return results

    def concurrent(self, streams: int) -> dict:
        prompts = [self.exact(2048, f"parallel-{streams}-{i}") for i in range(streams)]
        barrier = Barrier(streams)
        before = self.log_snapshot()
        with ThreadPoolExecutor(max_workers=streams) as pool:
            futures = [pool.submit(self.infer, messages, 2048, 128, barrier) for messages in prompts]
            results = [future.result() for future in futures]
        # Wall span includes queuing, prefill and decode. The second rate uses
        # only the observed interval from first visible output through last finish.
        first = min((m["_first_visible_at"] for m in results if m["_first_visible_at"] is not None), default=None)
        last = max(m["_finished_at"] for m in results)
        wall = last - min(m["_started_at"] for m in results)
        tokens = sum(m["completion_tokens"] for m in results)
        return {
            "streams": [public_metrics(m) for m in results],
            "aggregate_wall_tokens_per_second": tokens / wall if wall > 0 else None,
            "aggregate_visible_span_tokens_per_second": tokens / (last - first) if first is not None and last > first else None,
            "mtp_log_samples": self.mtp_since(before),
        }


SWEEP_FIELDS = (
    "mtp_enabled", "mtp_fixed_depth", "a8_prefill_enabled", "qwen4_ple_ssd_offload",
    "turboquant_kv_enabled", "turboquant_kv_scheme", "turboquant_kv_bits",
    "qwen35_ane_prefill_enabled",
)


def sweep_cases(model: str, entry: dict) -> dict:
    cases = {}
    if entry.get("mtp_compatible"):
        cases.update({
            "mtp_off": {"mtp_enabled": False, "mtp_fixed_depth": None},
            "mtp_adaptive": {"mtp_enabled": True, "mtp_fixed_depth": None},
            "mtp_depth_2": {"mtp_enabled": True, "mtp_fixed_depth": 2},
            "mtp_depth_4": {"mtp_enabled": True, "mtp_fixed_depth": 4},
        })
    else:
        cases["mtp"] = entry.get("mtp_compatibility_reason") or "No compatible MTP checkpoint in registry"
    if entry.get("a8_prefill_supported"):
        cases.update({
            "a8_off": {"a8_prefill_enabled": False, "qwen35_ane_prefill_enabled": False},
            "a8_on": {"a8_prefill_enabled": True, "qwen35_ane_prefill_enabled": False},
        })
    else:
        cases["a8_prefill"] = "oMLX reports A8 prefill unavailable for this checkpoint"
    if model.startswith("qwen4-") and entry.get("qwen4_ple_ssd_offload_supported"):
        cases.update({f"ple_{name}": {"qwen4_ple_ssd_offload": offload}
                      for name, offload in (("resident", False), ("ssd", True))})
    cases.update({
        "kv_native": {"turboquant_kv_enabled": False},
        "kv_affine8": {"turboquant_kv_enabled": True, "turboquant_kv_scheme": "affine8", "turboquant_kv_bits": 8},
    })
    if model.startswith("qwen3.5-"):
        if entry.get("ane_prefill_backend"):
            cases.update({
                "ane_off": {"qwen35_ane_prefill_enabled": False, "a8_prefill_enabled": False},
                "ane_on": {"qwen35_ane_prefill_enabled": True, "a8_prefill_enabled": False},
            })
        else:
            cases["ane_prefill"] = "oMLX reports ANE prefill unavailable for this checkpoint"
    return cases


def sweep(bench: Benchmark, results: dict) -> None:
    if not bench.admin:
        raise ValueError(f"Sweep needs oMLX Admin API access: {bench.admin_error}")
    original = bench.initial_model
    if original.get("pinned"):
        raise ValueError("Unpin the benchmark model before sweeping so oMLX cannot auto-reload it")
    fields = original.get("settings") or {}
    baseline = {key: fields[key] for key in SWEEP_FIELDS if key in fields}
    # A model with no saved settings has these dataclass defaults on the pinned runtime.
    baseline = {
        "mtp_enabled": False, "mtp_fixed_depth": None, "a8_prefill_enabled": None,
        "qwen4_ple_ssd_offload": False, "turboquant_kv_enabled": False,
        "turboquant_kv_scheme": "turboquant", "turboquant_kv_bits": 4,
        "qwen35_ane_prefill_enabled": False, **baseline,
    }
    bench.unload()
    try:
        for name, settings in sweep_cases(bench.model, original).items():
            print(f"Sweep: {name}", file=sys.stderr, flush=True)
            if isinstance(settings, str):
                results[name] = {"status": "skipped", "reason": settings}
                continue
            result = results[name] = {"requested": baseline | settings}
            try:
                bench.unload()
                bench.update(result["requested"])
                result["load"] = bench.load()
                result["cold_prefill"] = bench.cold(TARGET_LENGTHS[:2], name)
                result["solo_decode"] = bench.decode(3, name)
                result["ane_runtime"] = bench.client.json("/api/status").get("ane_prefill")
                result["status"] = "ok"
            except (APIError, ValueError) as exc:
                result.update(status="failed", error=str(exc))
    finally:
        bench.unload()
        bench.update(baseline)
        if original["loaded"]:
            bench.client.json(bench.client.admin_model(bench.model, "load"), method="POST")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default="http://127.0.0.1:8000")
    parser.add_argument("--model", required=True)
    parser.add_argument("--out", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--mode", choices=("quick", "full", "sweep"), default="quick")
    mode.add_argument("--sweep", action="store_const", const="sweep", dest="mode")
    parser.add_argument("--timeout", type=float, default=600)
    args = parser.parse_args()
    result = {
        "schema_version": 1, "model": args.model, "mode": args.mode, "base_url": args.base_url,
        "started_utc": datetime.now(timezone.utc).isoformat(), "corpus": corpus_manifest(),
    }
    errors = result["errors"] = {}
    try:
        bench = Benchmark(Client(args.base_url, args.timeout), args.model)
        result["environment"] = bench.environment()
        result["run_salt"] = bench.nonce
        if args.mode == "sweep":
            results = result["sweep"] = {}
            sweep(bench, results)
            for name, case in results.items():
                if case["status"] == "failed":
                    errors[name] = case["error"]
        else:
            result["load"] = bench.load()
            targets = TARGET_LENGTHS if args.mode == "full" else TARGET_LENGTHS[:1]
            cold = result["cold_prefill"] = {}
            for target in targets:
                print(f"Cold prefill: {target} native prompt tokens", file=sys.stderr, flush=True)
                try:
                    cold[str(target)] = bench.cold((target,), "matrix")[0]
                except (APIError, ValueError) as exc:
                    errors[f"cold_prefill_{target}"] = str(exc)
            stages = {
                "warm_prefix_cache": bench.warm,
                "solo_decode": lambda: bench.decode(3, "matrix"),
                "concurrent_2": lambda: bench.concurrent(2),
                "concurrent_4": lambda: bench.concurrent(4),
            }
            for name, stage in stages.items():
                print(name.replace("_", " "), file=sys.stderr, flush=True)
                try:
                    result[name] = stage()
                except (APIError, ValueError) as exc:
                    errors[name] = str(exc)
    except (APIError, OSError, ValueError) as exc:
        errors["setup_or_cleanup"] = str(exc)
    finally:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(result, indent=2) + "\n")
        print(args.out)
    if errors:
        for stage, message in errors.items():
            print(f"{stage}: {message}", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
