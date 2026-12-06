"""Pinned synthetic source files for native-token serving measurements."""

from __future__ import annotations

from collections.abc import Callable
from functools import lru_cache
import hashlib

CORPUS_VERSION = "job-queue-v1"
TARGET_LENGTHS = (2048, 8192, 32768)

PYTHON = '''# python/queue/{name}.py
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

@dataclass(frozen=True)
class {kind}Lease:
    job_id: str
    owner: str
    expires_at: datetime
    attempt: int = 0

    def renew(self, now: datetime, seconds: int) -> "{kind}Lease":
        if now >= self.expires_at:
            raise TimeoutError(f"lease expired: {{self.job_id}}")
        if seconds < 1:
            raise ValueError("renewal must leave time for another heartbeat")
        return {kind}Lease(self.job_id, self.owner, now + timedelta(seconds=seconds), self.attempt)

def choose_{name}(pending: list[{kind}Lease], owner: str) -> {kind}Lease | None:
    now = datetime.now(timezone.utc)
    ready = (job for job in pending if job.expires_at <= now and job.owner != owner)
    return min(ready, key=lambda job: (job.attempt, job.expires_at, job.job_id), default=None)
'''

TYPESCRIPT = '''// typescript/queue/{name}.ts
export interface {kind}Job {{
  id: string;
  nextRunMs: number;
  attempts: number;
  payload: Readonly<Record<string, unknown>>;
}}

export class {kind}RetryQueue {{
  private readonly pending = new Map<string, {kind}Job>();

  enqueue(job: {kind}Job): void {{
    if (this.pending.has(job.id)) throw new Error("duplicate job: " + job.id);
    this.pending.set(job.id, job);
  }}

  takeReady(now: number, limit: number): {kind}Job[] {{
    const ready = [...this.pending.values()]
      .filter(job => job.nextRunMs <= now)
      .sort((a, b) => a.nextRunMs - b.nextRunMs || a.id.localeCompare(b.id))
      .slice(0, limit);
    for (const job of ready) this.pending.delete(job.id);
    return ready;
  }}
}}
'''

RUST = '''// rust/queue/{name}.rs
use std::collections::BTreeMap;
use std::time::{{Duration, Instant}};

#[derive(Debug, Default)]
pub struct {kind}Scheduler {{
    retries: BTreeMap<(Instant, u64), String>,
}}

impl {kind}Scheduler {{
    pub fn schedule(&mut self, id: u64, body: String, attempts: u32) {{
        let delay = Duration::from_millis(100 * 2u64.pow(attempts.min(8)));
        self.retries.insert((Instant::now() + delay, id), body);
    }}

    pub fn take_ready(&mut self, now: Instant) -> Option<String> {{
        let key = self.retries.first_key_value().map(|(key, _)| *key)?;
        if key.0 <= now {{ self.retries.remove(&key) }} else {{ None }}
    }}
}}
'''

SUBSYSTEMS = (
    "archive", "billing", "catalog", "dispatch", "export", "feed", "index", "ingest",
    "invoice", "media", "notify", "reconcile", "report", "session", "sync", "upload",
)
STAGES = ("primary", "retry", "scheduled", "recovery", "interactive", "batch")


@lru_cache(maxsize=1)
def source_corpus() -> str:
    """Generate the same UTF-8 bytes on each host without external files."""
    return "\n".join(
        template.format(name=f"{system}_{stage}", kind=system.title() + stage.title())
        for system in SUBSYSTEMS for stage in STAGES
        for template in (PYTHON, TYPESCRIPT, RUST)
    )


def corpus_manifest() -> dict:
    return {"version": CORPUS_VERSION, "sha256": hashlib.sha256(source_corpus().encode()).hexdigest()}


def messages_for(source: str, salt: str) -> list[dict]:
    return [
        {"role": "system", "content": f"Benchmark request {salt}. You are reviewing an internal job queue."},
        {"role": "user", "content": (
            "Review the source below. Describe the data structures, invariants, scheduling policy, "
            "and tests in detail so a new maintainer can work on it.\n\n" + source
        )},
    ]


def exact_prompt(target: int, salt: str, count: Callable[[list[dict]], int]) -> list[dict]:
    """Fit the entire rendered chat prompt, including oMLX's generation prefix."""
    source = source_corpus()
    low, high = 0, len(source)
    closest = (0, 0)
    while low <= high:
        length = (low + high) // 2
        messages = messages_for(source[:length], salt)
        tokens = count(messages)
        if tokens == target:
            return messages
        if tokens < target:
            if tokens > closest[1]:
                closest = (length, tokens)
            low = length + 1
        else:
            high = length - 1

    # BPE merges near the cut can make the count non-monotonic.
    length, tokens = closest
    for end in range(max(0, length - 16), min(len(source), length + 24) + 1):
        messages = messages_for(source[:end], salt)
        if count(messages) == target:
            return messages
    # Appending space-separated ASCII tokens from slightly before the cut
    # guarantees hitting the exact token count even when a cut skips by 2.
    for back in range(0, min(length, 32) + 1):
        prefix = source[: length - back]
        base_tokens = count(messages_for(prefix, salt))
        if base_tokens == target:
            return messages_for(prefix, salt)
        if 0 < target - base_tokens <= 32:
            for pad in ("", "\n", " "):
                for extra in range(0, 34):
                    candidate = messages_for(prefix + pad + " x" * extra, salt)
                    if count(candidate) == target:
                        return candidate
    raise ValueError(f"Could not fit a prompt to exactly {target} model tokens")
