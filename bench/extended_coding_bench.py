#!/usr/bin/env python3
"""14-task extended coding + Pi-style multi-turn agentic benchmark for local MLX/Splash models.

Axes:
  1. Single-turn Hard Coding (10 tasks):
     - Original 6: alg_weighted_cooldown, parser_cron_next, bugfix_ttl_lru_cache,
       async_fifo_rate_limiter, longctx_ledger_reconcile (10.5K prompt), compiler_predicate_pushdown
     - New 4: sql_window_cte_bugfix (SQLite), ts_stream_framing (Node.js ESM),
       pkg_semver_solver (backtracking dependency resolver), concurrency_mvcc_kv (snapshot MVCC store)
  2. Multi-turn Pi-style Tool-Use Agentic Tasks (4 tasks, real `read`/`edit`/`bash` loop):
     - agent_multifile_bugfix (3-file Python ring-buffer + stale cache bug)
     - agent_ts_deep_merge (Node.js deep-merge + prototype-pollution + circular ref bugfix)
     - agent_sqlite_job_queue (Python SQLite retry/lock-leak CLI bugfix)
     - agent_tool_error_recovery (multi-step error recovery & trailing-newline tool turns)

Run `--self-test` to verify all 14 graders fail starter/empty code and pass reference solutions.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import textwrap
import time
from typing import Any
from urllib.request import Request, urlopen
import uuid


# =============================================================================
# 1. Single-Turn Hard Coding Tasks (10 tasks)
# =============================================================================


def _make_longctx_padding() -> str:
    modules = []
    for idx in range(1, 22):
        modules.append(f'''# === File: billing/subsystem_{idx:02d}.py ===
from dataclasses import dataclass
from decimal import Decimal, ROUND_HALF_UP
from typing import Dict, List, Optional

@dataclass(frozen=True)
class AuditRecord_{idx:02d}:
    event_id: str
    account_id: str
    currency: str
    minor_units: int
    sequence: int
    note: str = ""

class SubsystemProcessor_{idx:02d}:
    """Handles auxiliary validation and reporting slice {idx:02d} for the billing pipeline."""
    SUPPORTED_CURRENCIES = ("USD", "EUR", "GBP", "JPY", "CAD", "AUD")
    MINOR_FACTORS = {{"USD": 100, "EUR": 100, "GBP": 100, "JPY": 1, "CAD": 100, "AUD": 100}}

    def __init__(self, region_code: str = "eu-north-{idx:02d}") -> None:
        self.region_code = region_code
        self._seen: Dict[str, AuditRecord_{idx:02d}] = {{}}
        self._totals: Dict[str, int] = {{}}

    def format_major(self, currency: str, minor_units: int) -> str:
        factor = self.MINOR_FACTORS.get(currency, 100)
        if factor == 1:
            return f"{{minor_units}} {{currency}}"
        val = (Decimal(minor_units) / Decimal(factor)).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)
        return f"{{val}} {{currency}}"

    def ingest_preview(self, records: List[AuditRecord_{idx:02d}]) -> Dict[str, int]:
        out: Dict[str, int] = {{}}
        for rec in records:
            if rec.currency not in self.SUPPORTED_CURRENCIES:
                continue
            if rec.event_id in self._seen:
                continue
            self._seen[rec.event_id] = rec
            key = f"{{rec.account_id}}:{{rec.currency}}"
            out[key] = out.get(key, 0) + rec.minor_units
            self._totals[key] = self._totals.get(key, 0) + rec.minor_units
        return out

    def summarize_window(self, prefix: str) -> List[str]:
        lines: List[str] = []
        for key in sorted(self._totals):
            if key.startswith(prefix):
                acct, cur = key.split(":", 1)
                lines.append(f"{{self.region_code}}|{{acct}}|{{self.format_major(cur, self._totals[key])}}")
        return lines

    def health_snapshot(self) -> Dict[str, Optional[str]]:
        return {{
            "region": self.region_code,
            "seen_count": str(len(self._seen)),
            "bucket_count": str(len(self._totals)),
            "last_key": max(self._totals) if self._totals else None,
        }}
''')
    return "\n".join(modules)


LONGCTX_PADDING = _make_longctx_padding()


SINGLE_TURN_TASKS: list[dict[str, Any]] = [
    # --- Original 6 ---
    {
        "id": "alg_weighted_cooldown",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 function `schedule_jobs(jobs, cooldown)` in one ```python``` code block.

            Specification:
            - `jobs` is a list of tuples `(job_id: str, start: int, end: int, weight: int)` with `0 <= start < end` and `weight > 0`.
            - `cooldown` is a non-negative integer (`cooldown >= 0`).
            - If job A is selected and ends at `end_a`, the next selected job B must satisfy `start_b >= end_a + cooldown`.
            - Return `(max_weight: int, chosen_ids: list[str])` maximizing total weight.
            - `chosen_ids` must be ordered by strictly increasing job start time (if two selected jobs somehow tied on start, they couldn't both be selected because `start < end` and `cooldown >= 0`).
            - Tie-breaking: if multiple subsets achieve `max_weight`, choose the one whose `chosen_ids` list is lexicographically smallest (standard Python list comparison of strings).
            - Must run in O(N log N) time (N up to 3,000 jobs) with no recursion limit issues.
            - Handle empty input `[]` by returning `(0, [])`.
        """),
        "tests": textwrap.dedent("""\
            assert schedule_jobs([], cooldown=0) == (0, [])
            jobs1 = [("a", 1, 3, 5), ("b", 2, 5, 6), ("c", 4, 6, 5), ("d", 6, 7, 4)]
            assert schedule_jobs(jobs1, cooldown=0) == (14, ["a", "c", "d"])
            assert schedule_jobs(jobs1, cooldown=1) == (10, ["a", "c"])
            assert schedule_jobs(jobs1, cooldown=2) == (9, ["a", "d"])
            jobs2 = [("b", 0, 2, 5), ("a", 0, 2, 5), ("c", 3, 5, 5), ("d", 2, 5, 5)]
            assert schedule_jobs(jobs2, cooldown=1) == (10, ["a", "c"])
            assert schedule_jobs(jobs2, cooldown=0) == (10, ["a", "c"])
            jobs3 = [("z", 0, 1, 10), ("a", 0, 2, 10), ("b", 2, 3, 5), ("c", 1, 3, 5)]
            assert schedule_jobs(jobs3, cooldown=0) == (15, ["a", "b"])
            import time
            big = [(f"j{i:04d}", i * 3, i * 3 + 2, (i % 7) + 1) for i in range(2500)]
            t0 = time.monotonic()
            w, ids = schedule_jobs(big, cooldown=1)
            dt = time.monotonic() - t0
            assert len(ids) == 2500 and w == sum((i % 7) + 1 for i in range(2500))
            assert dt < 2.0, f"too slow: {dt:.2f}s"
        """),
        "reference": textwrap.dedent("""\
            from bisect import bisect_right

            def schedule_jobs(jobs, cooldown):
                if not jobs:
                    return (0, [])
                # Sort by end time so predecessor binary search is O(log N)
                ordered = sorted(jobs, key=lambda x: (x[2], x[1], x[0]))
                n = len(ordered)
                ends = [j[2] for j in ordered]
                # Precompute rightmost valid predecessor p[i] (1-indexed DP)
                dp_w = [0] * (n + 1)
                # Store linked-list choice or compare lexicographically only on weight ties.
                # For true lexicographic order by start time: sort by start time descending!
                by_start = sorted(jobs, key=lambda x: (x[1], x[0]))
                starts = [j[1] for j in by_start]
                m = len(by_start)
                # Backwards DP: best[i] = (max_weight, chosen_head_id, next_idx) from suffix i..m-1
                # Compare lists lazily using next pointers on ties.
                best_w = [0] * (m + 1)
                best_pick = [None] * (m + 1)  # (job_id, next_state_idx) or None

                def cmp_seq(node_a, node_b):
                    while node_a is not None and node_b is not None:
                        if node_a[0] != node_b[0]:
                            return -1 if node_a[0] < node_b[0] else 1
                        node_a = best_pick[node_a[1]]
                        node_b = best_pick[node_b[1]]
                    if node_a is None and node_b is None:
                        return 0
                    return -1 if node_a is None else 1

                for i in range(m - 1, -1, -1):
                    jid, st, en, wt = by_start[i]
                    nxt = bisect_right(starts, en + cooldown - 1, i + 1)
                    take_w = wt + best_w[nxt]
                    skip_w = best_w[i + 1]
                    if take_w > skip_w:
                        best_w[i] = take_w
                        best_pick[i] = (jid, nxt)
                    elif skip_w > take_w:
                        best_w[i] = skip_w
                        best_pick[i] = best_pick[i + 1]
                    else:
                        cand = (jid, nxt)
                        if cmp_seq(cand, best_pick[i + 1]) <= 0:
                            best_w[i] = take_w
                            best_pick[i] = cand
                        else:
                            best_w[i] = skip_w
                            best_pick[i] = best_pick[i + 1]

                res = []
                cur = best_pick[0]
                while cur is not None:
                    res.append(cur[0])
                    cur = best_pick[cur[1]]
                return (best_w[0], res)
        """),
    },
    {
        "id": "parser_cron_next",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 function `next_cron_time(expr: str, after: datetime) -> datetime` in one ```python``` code block.

            Specification (standard 5-field cron: `minute hour day_of_month month day_of_week`):
            - Return the earliest `datetime` (with seconds=0, microsecond=0, preserving `after.tzinfo`) strictly greater than `after` that matches `expr`.
            - Field ranges:
              - minute: 0-59
              - hour: 0-23
              - day_of_month (DOM): 1-31
              - month: 1-12 (also accept case-insensitive JAN..DEC)
              - day_of_week (DOW): 0-7 where BOTH 0 and 7 mean Sunday, 1=Mon .. 6=Sat (also accept case-insensitive SUN..SAT)
            - Syntax supported in every field: `*`, `*/step`, `a`, `a-b`, `a-b/step`, `a/step`, and comma-separated lists of these.
            - Standard Vixie/POSIX cron DOM vs DOW semantics:
              - If BOTH DOM and DOW are restricted (neither raw field is `*`), match if EITHER DOM OR DOW matches!
              - If either raw field is `*`, both must match (effectively the non-`*` one restricts).
              - Note: `*/1` counts as restricted (not literally `*`).
            - Validate invalid expressions (wrong field count, out-of-range numbers, step <= 0, reversed range `a > b`, unknown token) by raising `ValueError`.
            - Must efficiently handle sparse dates like Feb 29 (`0 0 29 2 *`) across leap years (jumping days/months instead of stepping minute-by-minute across 4 years).
            - Raise `ValueError` if no matching datetime exists within 8 years (e.g. `0 0 31 2 *`).
        """),
        "tests": textwrap.dedent("""\
            from datetime import datetime, timezone
            assert next_cron_time("*/15 * * * *", datetime(2025, 3, 10, 14, 14, 59)) == datetime(2025, 3, 10, 14, 15, 0)
            assert next_cron_time("*/15 * * * *", datetime(2025, 3, 10, 14, 15, 0)) == datetime(2025, 3, 10, 14, 30, 0)
            assert next_cron_time("0 0 29 2 *", datetime(2025, 1, 1, 0, 0)) == datetime(2028, 2, 29, 0, 0)
            assert next_cron_time("30 9 15 * MON", datetime(2025, 3, 9, 10, 0)) == datetime(2025, 3, 10, 9, 30)
            assert next_cron_time("30 9 15 * MON", datetime(2025, 3, 10, 9, 30)) == datetime(2025, 3, 15, 9, 30)
            assert next_cron_time("0 8 * JAN,DEC 7", datetime(2025, 1, 1, 0, 0, tzinfo=timezone.utc)) == datetime(2025, 1, 5, 8, 0, tzinfo=timezone.utc)
            assert next_cron_time("5/20 10-14/2 * * *", datetime(2025, 6, 1, 10, 25)) == datetime(2025, 6, 1, 10, 45)
            for bad in ["* * *", "60 * * * *", "* * 0 * *", "5-2 * * * *", "*/0 * * * *", "0 0 31 2 *"]:
                try:
                    next_cron_time(bad, datetime(2025, 1, 1, 0, 0))
                    assert False, f"Should have raised ValueError for {bad}"
                except ValueError:
                    pass
        """),
        "reference": textwrap.dedent("""\
            import calendar
            from datetime import datetime, timedelta

            _MONTHS = {m: i for i, m in enumerate(["JAN","FEB","MAR","APR","MAY","JUN","JUL","AUG","SEP","OCT","NOV","DEC"], 1)}
            _DOWS = {d: i for i, d in enumerate(["SUN","MON","TUE","WED","THU","FRI","SAT"], 0)}

            def _parse_field(raw: str, lo: int, hi: int, names: dict[str, int] | None = None, is_dow: bool = False) -> set[int]:
                if not raw:
                    raise ValueError("empty field")
                out: set[int] = set()
                for part in raw.split(","):
                    if not part:
                        raise ValueError("empty item")
                    if "/" in part:
                        pieces = part.split("/")
                        if len(pieces) != 2 or not pieces[1].isdigit():
                            raise ValueError(f"bad step: {part}")
                        step = int(pieces[1])
                        if step <= 0:
                            raise ValueError("step <= 0")
                        base = pieces[0]
                    else:
                        step = 1
                        base = part

                    def parse_atom(tok: str) -> int:
                        up = tok.upper()
                        if names and up in names:
                            return names[up]
                        if not tok.isdigit():
                            raise ValueError(f"bad token: {tok}")
                        v = int(tok)
                        if v < lo or v > hi:
                            raise ValueError(f"out of range: {v}")
                        return v

                    if base == "*":
                        start, end = lo, hi
                    elif "-" in base:
                        ab = base.split("-")
                        if len(ab) != 2:
                            raise ValueError(f"bad range: {base}")
                        start, end = parse_atom(ab[0]), parse_atom(ab[1])
                        if start > end:
                            raise ValueError(f"reversed range: {base}")
                    else:
                        start = parse_atom(base)
                        end = hi if "/" in part else start
                    for v in range(start, end + 1, step):
                        out.add(0 if (is_dow and v == 7) else v)
                if not out:
                    raise ValueError("empty set")
                return out

            def next_cron_time(expr: str, after: datetime) -> datetime:
                fields = expr.strip().split()
                if len(fields) != 5:
                    raise ValueError("need 5 fields")
                mins = sorted(_parse_field(fields[0], 0, 59))
                hours = sorted(_parse_field(fields[1], 0, 23))
                doms = _parse_field(fields[2], 1, 31)
                months = sorted(_parse_field(fields[3], 1, 12, _MONTHS))
                dows = _parse_field(fields[4], 0, 7, _DOWS, is_dow=True)
                dom_star = fields[2] == "*"
                dow_star = fields[4] == "*"

                cand = after.replace(second=0, microsecond=0) + timedelta(minutes=1)
                limit_year = after.year + 8

                while cand.year <= limit_year:
                    if cand.month not in months:
                        nxt_m = next((m for m in months if m > cand.month), None)
                        if nxt_m is not None:
                            cand = cand.replace(month=nxt_m, day=1, hour=0, minute=0)
                        else:
                            cand = cand.replace(year=cand.year + 1, month=months[0], day=1, hour=0, minute=0)
                        continue

                    cron_dow = (cand.weekday() + 1) % 7
                    dom_ok = cand.day in doms
                    dow_ok = cron_dow in dows
                    if not dom_star and not dow_star:
                        day_ok = dom_ok or dow_ok
                    else:
                        day_ok = dom_ok and dow_ok

                    if not day_ok:
                        cand = (cand + timedelta(days=1)).replace(hour=0, minute=0)
                        continue

                    if cand.hour not in hours:
                        nxt_h = next((h for h in hours if h > cand.hour), None)
                        if nxt_h is not None:
                            cand = cand.replace(hour=nxt_h, minute=mins[0])
                        else:
                            cand = (cand + timedelta(days=1)).replace(hour=0, minute=0)
                        continue

                    if cand.minute not in mins:
                        nxt_min = next((m for m in mins if m > cand.minute), None)
                        if nxt_min is not None:
                            cand = cand.replace(minute=nxt_min)
                        else:
                            cand = (cand + timedelta(hours=1)).replace(minute=0)
                        continue

                    return cand
                raise ValueError("no match within 8 years")
        """),
    },
    {
        "id": "bugfix_ttl_lru_cache",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            The following `TTLLRUCache` class has 4 subtle bugs. Fix ALL of them and return the corrected complete class in one ```python``` code block.

            ```python
            from collections import OrderedDict

            class TTLLRUCache:
                def __init__(self, maxsize: int, default_ttl: float, clock=None):
                    if maxsize <= 0 or default_ttl <= 0:
                        raise ValueError("maxsize and default_ttl must be positive")
                    self.maxsize = maxsize
                    self.default_ttl = default_ttl
                    self.clock = clock or (lambda: 0.0)
                    self._data = OrderedDict()  # key -> (value, expires_at)

                def _purge_expired(self, now: float) -> None:
                    for k in list(self._data.keys()):
                        _, exp = self._data[k]
                        if exp < now:
                            del self._data[k]

                def get(self, key, default=None):
                    now = self.clock()
                    item = self._data.get(key)
                    if item is None:
                        return default
                    val, exp = item
                    if exp < now:
                        del self._data[key]
                        return default
                    return val

                def set(self, key, value, ttl=None):
                    now = self.clock()
                    use_ttl = self.default_ttl if ttl is None else ttl
                    if use_ttl <= 0:
                        self._data.pop(key, None)
                        return
                    if key in self._data:
                        self._data[key] = (value, now + use_ttl)
                        return
                    if len(self._data) >= self.maxsize:
                        self._data.popitem(last=False)
                    self._data[key] = (value, now + use_ttl)

                def __len__(self) -> int:
                    return len(self._data)
            ```

            Requirements:
            1. Expiration boundary is inclusive: an entry with `expires_at <= now` is expired.
            2. Both `get()` (on cache hit) and `set()` (on updating an existing key) MUST refresh LRU recency.
            3. On `set()` when at capacity for a new key, purge expired entries BEFORE evicting a live LRU entry.
            4. `__len__()` must return only the count of currently non-expired entries (and purge expired ones).
            5. Add `keys()` returning non-expired keys in LRU-to-MRU order.
        """),
        "tests": textwrap.dedent("""\
            now = [10.0]
            c = TTLLRUCache(maxsize=2, default_ttl=5.0, clock=lambda: now[0])
            c.set("a", 1)
            c.set("b", 2)
            assert c.get("a") == 1
            c.set("c", 3)
            assert c.get("b") is None and c.get("a") == 1 and c.get("c") == 3
            assert c.keys() == ["a", "c"]
            now[0] = 15.0
            assert c.get("a") is None
            assert len(c) == 0
            c.set("x", 10, ttl=1.0)
            c.set("y", 20, ttl=10.0)
            now[0] = 16.0
            c.set("z", 30, ttl=10.0)
            assert c.get("y") == 20 and c.get("z") == 30 and c.keys() == ["y", "z"]
            c.set("y", 21, ttl=10.0)
            c.set("w", 40, ttl=10.0)
            assert c.get("z") is None and c.get("y") == 21 and c.get("w") == 40
        """),
        "reference": textwrap.dedent("""\
            from collections import OrderedDict

            class TTLLRUCache:
                def __init__(self, maxsize: int, default_ttl: float, clock=None):
                    if maxsize <= 0 or default_ttl <= 0:
                        raise ValueError("maxsize and default_ttl must be positive")
                    self.maxsize = maxsize
                    self.default_ttl = default_ttl
                    self.clock = clock or (lambda: 0.0)
                    self._data = OrderedDict()

                def _purge_expired(self, now: float) -> None:
                    for k in list(self._data.keys()):
                        _, exp = self._data[k]
                        if exp <= now:
                            del self._data[k]

                def get(self, key, default=None):
                    now = self.clock()
                    item = self._data.get(key)
                    if item is None:
                        return default
                    val, exp = item
                    if exp <= now:
                        del self._data[key]
                        return default
                    self._data.move_to_end(key)
                    return val

                def set(self, key, value, ttl=None):
                    now = self.clock()
                    use_ttl = self.default_ttl if ttl is None else ttl
                    if use_ttl <= 0:
                        self._data.pop(key, None)
                        return
                    if key in self._data:
                        self._data[key] = (value, now + use_ttl)
                        self._data.move_to_end(key)
                        return
                    if len(self._data) >= self.maxsize:
                        self._purge_expired(now)
                    while len(self._data) >= self.maxsize:
                        self._data.popitem(last=False)
                    self._data[key] = (value, now + use_ttl)

                def __len__(self) -> int:
                    self._purge_expired(self.clock())
                    return len(self._data)

                def keys(self) -> list:
                    self._purge_expired(self.clock())
                    return list(self._data.keys())
        """),
    },
    {
        "id": "async_fifo_rate_limiter",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 class `AsyncTokenBucket` using `asyncio` in one ```python``` code block.

            Specification:
            - `__init__(self, rate: float, capacity: float)`:
              - `rate > 0` tokens per second, `capacity > 0` max tokens (starts full at `capacity`).
              - Raise `ValueError` if `rate <= 0` or `capacity <= 0`.
            - `try_acquire(self, tokens: float = 1.0) -> bool`:
              - Raise `ValueError` if `tokens <= 0` or `tokens > capacity`.
              - Non-blocking. If NO waiters are currently queued AND available tokens >= `tokens`, deduct and return `True`; else return `False`.
            - `async def acquire(self, tokens: float = 1.0) -> None`:
              - Raise `ValueError` if `tokens <= 0` or `tokens > capacity`.
              - Strictly FIFO fairness across waiting coroutines: a later caller requesting 1 token MUST NOT jump ahead of an earlier queued caller waiting for 4 tokens.
              - Cancellation safety: if a queued caller is cancelled (e.g. via `asyncio.wait_for` timeout or `task.cancel()`), it must NOT consume tokens and must immediately unblock subsequent waiters that can now be satisfied.
              - Use `asyncio.get_running_loop().time()` for monotonic timing.
        """),
        "tests": textwrap.dedent("""\
            import asyncio

            async def run_tests():
                for bad_r, bad_c in [(0, 5), (-1, 5), (5, 0)]:
                    try:
                        AsyncTokenBucket(bad_r, bad_c)
                        assert False
                    except ValueError:
                        pass
                tb = AsyncTokenBucket(rate=20.0, capacity=5.0)
                assert tb.try_acquire(4.0) is True
                assert tb.try_acquire(2.0) is False
                order = []
                async def w(name, n):
                    await tb.acquire(n)
                    order.append(name)
                t1 = asyncio.create_task(w("big", 4.0))
                await asyncio.sleep(0.01)
                assert tb.try_acquire(1.0) is False
                t2 = asyncio.create_task(w("small", 1.0))
                await asyncio.gather(t1, t2)
                assert order == ["big", "small"], f"FIFO violated: {order}"

                tb2 = AsyncTokenBucket(rate=10.0, capacity=5.0)
                assert tb2.try_acquire(5.0) is True
                t_cancel = asyncio.create_task(tb2.acquire(5.0))
                await asyncio.sleep(0.01)
                t_next = asyncio.create_task(tb2.acquire(1.0))
                await asyncio.sleep(0.12)
                t_cancel.cancel()
                try:
                    await t_cancel
                except asyncio.CancelledError:
                    pass
                await asyncio.wait_for(t_next, timeout=0.15)

            asyncio.run(run_tests())
        """),
        "reference": textwrap.dedent("""\
            import asyncio
            from collections import deque

            class AsyncTokenBucket:
                def __init__(self, rate: float, capacity: float) -> None:
                    if rate <= 0 or capacity <= 0:
                        raise ValueError("rate and capacity must be positive")
                    self.rate = float(rate)
                    self.capacity = float(capacity)
                    self._tokens = float(capacity)
                    self._last_time: float | None = None
                    self._waiters: deque[tuple[float, asyncio.Future]] = deque()
                    self._timer: asyncio.TimerHandle | None = None

                def _now(self) -> float:
                    try:
                        return asyncio.get_running_loop().time()
                    except RuntimeError:
                        import time
                        return time.monotonic()

                def _refill(self) -> None:
                    now = self._now()
                    if self._last_time is None:
                        self._last_time = now
                        return
                    dt = max(0.0, now - self._last_time)
                    self._last_time = now
                    self._tokens = min(self.capacity, self._tokens + dt * self.rate)

                def _prune_front(self) -> None:
                    while self._waiters and self._waiters[0][1].done():
                        self._waiters.popleft()

                def _drain(self) -> None:
                    if self._timer is not None:
                        self._timer.cancel()
                        self._timer = None
                    self._refill()
                    while True:
                        self._prune_front()
                        if not self._waiters:
                            return
                        need, fut = self._waiters[0]
                        if self._tokens + 1e-12 >= need:
                            self._waiters.popleft()
                            self._tokens = max(0.0, self._tokens - need)
                            if not fut.done():
                                fut.set_result(None)
                        else:
                            delay = (need - self._tokens) / self.rate
                            loop = asyncio.get_running_loop()
                            self._timer = loop.call_later(max(delay, 0.0005), self._drain)
                            return

                def try_acquire(self, tokens: float = 1.0) -> bool:
                    if tokens <= 0 or tokens > self.capacity:
                        raise ValueError("invalid token count")
                    self._prune_front()
                    if self._waiters:
                        return False
                    self._refill()
                    if self._tokens + 1e-12 >= tokens:
                        self._tokens = max(0.0, self._tokens - tokens)
                        return True
                    return False

                async def acquire(self, tokens: float = 1.0) -> None:
                    if tokens <= 0 or tokens > self.capacity:
                        raise ValueError("invalid token count")
                    if self.try_acquire(tokens):
                        return
                    loop = asyncio.get_running_loop()
                    fut = loop.create_future()
                    self._waiters.append((float(tokens), fut))
                    self._drain()
                    try:
                        await fut
                    except asyncio.CancelledError:
                        self._drain()
                        raise
        """),
    },
    {
        "id": "longctx_ledger_reconcile",
        "kind": "python",
        "prompt": textwrap.dedent(f"""\
            You are working inside a large billing repository. Below are existing auxiliary modules for context.
            Read the specification at the bottom carefully and write ONLY the requested function `reconcile_ledger(events, fx_rates)` in one ```python``` code block.

            {LONGCTX_PADDING}

            # === Task Specification ===
            Implement `reconcile_ledger(events: list[dict], fx_rates: dict[str, Decimal]) -> dict`:
            - Each event dict has: `event_id` (str), `account_id` (str), `seq` (int), `kind` (`"credit" | "debit" | "refund" | "void"`), `currency` (str), `minor_units` (int >= 0), and optional `ref_event_id` (str).
            - `fx_rates` maps currency code -> `Decimal` multiplier converting 1 major unit of that currency to USD (e.g. `Decimal("1.10")` for EUR, `Decimal("1.00")` for USD, `Decimal("0.0067")` for JPY).
            - Currency minor factors: `JPY` = 1, all others = 100.
            - Deduplication & ordering:
              1. Events may arrive out of order and with duplicate `event_id`s.
              2. Deduplicate by `event_id` keeping the FIRST occurrence in input order.
              3. Process unique events ordered by `(seq, event_id)`.
            - Event semantics:
              - `"credit"`: adds `+minor_units` to `(account_id, currency)`.
              - `"debit"`: adds `-minor_units` to `(account_id, currency)`.
              - `"refund"`: requires `ref_event_id` referring to an earlier processed `"debit"` event on the SAME `account_id` and `currency` that has not been voided; adds `+minor_units` (capped so cumulative refunds against that debit never exceed the original debit's `minor_units`; any excess is ignored and added to `ignored_events`). If `ref_event_id` is invalid/unknown/voided/mismatched, record `event_id` in `ignored_events`.
              - `"void"`: voids `ref_event_id` if it refers to an earlier processed `"credit"` or `"debit"` (not already voided and with no refunds already applied to it) by reversing its balance effect. Otherwise record `event_id` in `ignored_events`.
            - Return dict:
              - `"balances"`: `dict[str, dict[str, int]]` mapping `account_id -> {{currency: minor_units}}` (omit currencies whose final balance is 0; omit accounts with no non-zero currencies).
              - `"usd_totals"`: `dict[str, str]` mapping each account_id present in `"balances"` to total USD value quantized to 2 decimal places (`ROUND_HALF_UP`) as a string (e.g. `"12.34"` or `"-5.00"`).
              - `"ignored_events"`: `list[str]` of ignored `event_id`s in processing order.
        """),
        "tests": textwrap.dedent("""\
            from decimal import Decimal
            fx = {"USD": Decimal("1.00"), "EUR": Decimal("1.10"), "JPY": Decimal("0.007")}
            events = [
                {"event_id": "e4", "account_id": "a1", "seq": 4, "kind": "refund", "currency": "USD", "minor_units": 700, "ref_event_id": "e2"},
                {"event_id": "e1", "account_id": "a1", "seq": 1, "kind": "credit", "currency": "USD", "minor_units": 2000},
                {"event_id": "e1", "account_id": "a1", "seq": 1, "kind": "credit", "currency": "USD", "minor_units": 99999},
                {"event_id": "e2", "account_id": "a1", "seq": 2, "kind": "debit", "currency": "USD", "minor_units": 1000},
                {"event_id": "e3", "account_id": "a1", "seq": 3, "kind": "refund", "currency": "USD", "minor_units": 600, "ref_event_id": "e2"},
                {"event_id": "e5", "account_id": "a1", "seq": 5, "kind": "void", "currency": "USD", "minor_units": 0, "ref_event_id": "e2"},
                {"event_id": "e6", "account_id": "a1", "seq": 6, "kind": "credit", "currency": "EUR", "minor_units": 1000},
                {"event_id": "e7", "account_id": "a2", "seq": 2, "kind": "credit", "currency": "JPY", "minor_units": 500},
                {"event_id": "e8", "account_id": "a2", "seq": 3, "kind": "void", "currency": "JPY", "minor_units": 0, "ref_event_id": "e7"},
                {"event_id": "e9", "account_id": "a1", "seq": 7, "kind": "credit", "currency": "JPY", "minor_units": 1000},
            ]
            out = reconcile_ledger(events, fx)
            assert out["balances"] == {"a1": {"USD": 2000, "EUR": 1000, "JPY": 1000}}, out
            assert out["usd_totals"] == {"a1": "38.00"}, out
            assert out["ignored_events"] == ["e4", "e5"], out
        """),
        "reference": textwrap.dedent("""\
            from decimal import Decimal, ROUND_HALF_UP

            def reconcile_ledger(events, fx_rates):
                seen = set()
                unique = []
                for ev in events:
                    eid = ev["event_id"]
                    if eid not in seen:
                        seen.add(eid)
                        unique.append(ev)
                unique.sort(key=lambda e: (e["seq"], e["event_id"]))

                balances = {}
                processed = {}
                voided = set()
                refunded = {}
                ignored = []

                def add_bal(acct, cur, delta):
                    d = balances.setdefault(acct, {})
                    d[cur] = d.get(cur, 0) + delta

                for ev in unique:
                    eid = ev["event_id"]
                    acct = ev["account_id"]
                    cur = ev["currency"]
                    amt = int(ev["minor_units"])
                    kind = ev["kind"]
                    if kind == "credit":
                        add_bal(acct, cur, amt)
                        processed[eid] = ev
                    elif kind == "debit":
                        add_bal(acct, cur, -amt)
                        processed[eid] = ev
                        refunded[eid] = 0
                    elif kind == "refund":
                        ref_id = ev.get("ref_event_id")
                        ref = processed.get(ref_id)
                        if (
                            ref is None
                            or ref["kind"] != "debit"
                            or ref_id in voided
                            or ref["account_id"] != acct
                            or ref["currency"] != cur
                        ):
                            ignored.append(eid)
                            continue
                        rem = int(ref["minor_units"]) - refunded[ref_id]
                        if rem <= 0:
                            ignored.append(eid)
                            continue
                        applied = min(amt, rem)
                        add_bal(acct, cur, applied)
                        refunded[ref_id] += applied
                        if amt > rem:
                            ignored.append(eid)
                        processed[eid] = ev
                    elif kind == "void":
                        ref_id = ev.get("ref_event_id")
                        ref = processed.get(ref_id)
                        if (
                            ref is None
                            or ref["kind"] not in ("credit", "debit")
                            or ref_id in voided
                            or refunded.get(ref_id, 0) > 0
                        ):
                            ignored.append(eid)
                            continue
                        voided.add(ref_id)
                        delta = -int(ref["minor_units"]) if ref["kind"] == "credit" else int(ref["minor_units"])
                        add_bal(ref["account_id"], ref["currency"], delta)
                        processed[eid] = ev
                    else:
                        ignored.append(eid)

                clean_bal = {}
                usd_totals = {}
                for acct, cur_map in balances.items():
                    nz = {c: v for c, v in cur_map.items() if v != 0}
                    if not nz:
                        continue
                    clean_bal[acct] = nz
                    total_usd = Decimal("0")
                    for c, v in nz.items():
                        factor = Decimal("1") if c == "JPY" else Decimal("100")
                        total_usd += (Decimal(v) / factor) * fx_rates[c]
                    usd_totals[acct] = str(total_usd.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP))

                return {"balances": clean_bal, "usd_totals": usd_totals, "ignored_events": ignored}
        """),
    },
    {
        "id": "compiler_predicate_pushdown",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 relational-algebra query optimizer in one ```python``` code block.

            Use these exact AST dataclasses:
            - `Scan(table: str, columns: tuple[str, ...])`
            - `Filter(predicate: tuple[str, str, object], child)` — predicate is `(col, op, val)` where `op` in `("==", "!=", "<", "<=", ">", ">=", "is_null", "not_null")`.
            - `Join(join_type: str, left, right, left_key: str, right_key: str)` — `join_type` in `("inner", "left")`. Assume column names across `left` and `right` are disjoint.
            - `Project(columns: tuple[str, ...], child)`

            Implement TWO functions:
            1. `optimize(plan)`: pushes `Filter` nodes as far down toward `Scan` nodes as semantically valid:
               - Through `Project`: push below `Project` iff `col` is in `child`'s output columns (which is always true for valid plans).
               - Through `Inner Join`: push to `left` if `col` belongs to `left`, or to `right` if `col` belongs to `right`.
               - Through `Left Join`:
                 - If `col` belongs to `left`: ALWAYS safe to push to `left`.
                 - If `col` belongs to `right`: **NEVER** push below the `Left Join` if `op == "is_null"` or if the predicate could evaluate to True on NULL! Even for NULL-rejecting predicates (like `==`, `!=`, `<`, `<=`, `>`, `>=`, `not_null`), pushing a right-side filter below a LEFT JOIN changes unmatched left rows (turning them into NULL-padded rows instead of filtering them out) — so a filter on a right-side column above a LEFT JOIN MUST STAY ABOVE the LEFT JOIN!
               - Adjacent `Filter` nodes above a `Join` must still allow OTHER pushable filters to pass through (e.g. `Filter(left_col) -> Filter(right_col) -> LeftJoin` MUST push `Filter(left_col)` into `left` while keeping `Filter(right_col)` above `LeftJoin`).
            2. `eval_plan(plan, tables: dict[str, list[dict]]) -> list[dict]`: executes the AST (for `left` join, unmatched left rows emit `None` for all right columns; comparisons against `None` return False except `is_null` / `not_null`).
        """),
        "tests": textwrap.dedent("""\
            tables = {
                "users": [
                    {"uid": 1, "country": "US"},
                    {"uid": 2, "country": "DE"},
                    {"uid": 3, "country": "US"},
                ],
                "orders": [
                    {"oid": 10, "ouid": 1, "amount": 50},
                    {"oid": 11, "ouid": 1, "amount": 200},
                    {"oid": 12, "ouid": 2, "amount": 300},
                ],
            }
            u = Scan("users", ("uid", "country"))
            o = Scan("orders", ("oid", "ouid", "amount"))
            inner_plan = Filter(("country", "==", "US"), Filter(("amount", ">", 100), Join("inner", u, o, "uid", "ouid")))
            opt_inner = optimize(inner_plan)
            assert isinstance(opt_inner, Join)
            assert isinstance(opt_inner.left, Filter) and opt_inner.left.predicate == ("country", "==", "US")
            assert isinstance(opt_inner.right, Filter) and opt_inner.right.predicate == ("amount", ">", 100)
            assert eval_plan(inner_plan, tables) == eval_plan(opt_inner, tables)

            left_plan = Filter(("country", "==", "US"), Filter(("amount", "is_null", None), Join("left", u, o, "uid", "ouid")))
            opt_left = optimize(left_plan)
            above_l = 0
            root_l = opt_left
            while isinstance(root_l, Filter):
                above_l += 1
                root_l = root_l.child
            assert above_l == 1 and isinstance(root_l, Join)
            assert isinstance(root_l.left, Filter) and root_l.left.predicate == ("country", "==", "US")
            assert isinstance(root_l.right, Scan)
            res_before = eval_plan(left_plan, tables)
            res_after = eval_plan(opt_left, tables)
            assert res_before == res_after
            assert len(res_after) == 1 and res_after[0]["uid"] == 3 and res_after[0]["amount"] is None
        """),
        "reference": textwrap.dedent("""\
            from dataclasses import dataclass

            @dataclass(frozen=True)
            class Scan:
                table: str
                columns: tuple[str, ...]

            @dataclass(frozen=True)
            class Filter:
                predicate: tuple[str, str, object]
                child: object

            @dataclass(frozen=True)
            class Join:
                join_type: str
                left: object
                right: object
                left_key: str
                right_key: str

            @dataclass(frozen=True)
            class Project:
                columns: tuple[str, ...]
                child: object

            def _cols(node) -> set[str]:
                if isinstance(node, Scan):
                    return set(node.columns)
                if isinstance(node, Filter):
                    return _cols(node.child)
                if isinstance(node, Project):
                    return set(node.columns)
                if isinstance(node, Join):
                    return _cols(node.left) | _cols(node.right)
                raise TypeError(node)

            def _push_one(pred, node):
                col = pred[0]
                if isinstance(node, Scan):
                    return Filter(pred, node)
                if isinstance(node, Filter):
                    return Filter(node.predicate, _push_one(pred, node.child))
                if isinstance(node, Project):
                    if col in _cols(node.child):
                        return Project(node.columns, _push_one(pred, node.child))
                    return Filter(pred, node)
                if isinstance(node, Join):
                    lcols = _cols(node.left)
                    rcols = _cols(node.right)
                    if col in lcols:
                        return Join(node.join_type, _push_one(pred, node.left), node.right, node.left_key, node.right_key)
                    if col in rcols and node.join_type == "inner":
                        return Join(node.join_type, node.left, _push_one(pred, node.right), node.left_key, node.right_key)
                    return Filter(pred, node)
                return Filter(pred, node)

            def optimize(plan):
                if isinstance(plan, Scan):
                    return plan
                if isinstance(plan, Project):
                    return Project(plan.columns, optimize(plan.child))
                if isinstance(plan, Join):
                    return Join(plan.join_type, optimize(plan.left), optimize(plan.right), plan.left_key, plan.right_key)
                if isinstance(plan, Filter):
                    child = optimize(plan.child)
                    return _push_one(plan.predicate, child)
                return plan

            def _match(row: dict, pred) -> bool:
                col, op, val = pred
                v = row.get(col)
                if op == "is_null":
                    return v is None
                if op == "not_null":
                    return v is not None
                if v is None:
                    return False
                if op == "==": return v == val
                if op == "!=": return v != val
                if op == "<":  return v < val
                if op == "<=": return v <= val
                if op == ">":  return v > val
                if op == ">=": return v >= val
                raise ValueError(op)

            def eval_plan(plan, tables):
                if isinstance(plan, Scan):
                    return [{c: r.get(c) for c in plan.columns} for r in tables[plan.table]]
                if isinstance(plan, Filter):
                    return [r for r in eval_plan(plan.child, tables) if _match(r, plan.predicate)]
                if isinstance(plan, Project):
                    return [{c: r[c] for c in plan.columns} for r in eval_plan(plan.child, tables)]
                if isinstance(plan, Join):
                    lrows = eval_plan(plan.left, tables)
                    rrows = eval_plan(plan.right, tables)
                    rcols = _cols(plan.right)
                    out = []
                    for lr in lrows:
                        matched = False
                        lk = lr.get(plan.left_key)
                        for rr in rrows:
                            if lk is not None and lk == rr.get(plan.right_key):
                                matched = True
                                out.append({**lr, **rr})
                        if not matched and plan.join_type == "left":
                            out.append({**lr, **{c: None for c in rcols}})
                    return out
                raise TypeError(plan)
        """),
    },

    # --- New 4 Hard Single-Turn Tasks (SQL, Node/TS, Semver SAT, MVCC) ---
    {
        "id": "sql_window_cte_bugfix",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a Python 3 constant string `SQL_QUERY: str` (valid SQLite 3.35+ SQL) inside one ```python``` code block.

            Schema in SQLite:
            ```sql
            CREATE TABLE events (
                event_id   TEXT NOT NULL,
                user_id    TEXT NOT NULL,
                ts         INTEGER NOT NULL, -- epoch seconds
                event_type TEXT NOT NULL,    -- 'view' | 'purchase' | 'refund'
                amount     INTEGER           -- cents; may be NULL for 'view'
            );
            ```

            Specification for `SQL_QUERY`:
            1. Deduplicate rows with the same `event_id` by keeping the row with the earliest `(ts, rowid)`.
            2. Group each user's deduplicated events (ordered by `ts ASC, event_id ASC`) into sessions:
               - A new session starts for a user whenever there is no prior event for that user OR `ts - prev_ts > 1800` (strictly greater than 1800 seconds; a gap of exactly 1800 stays in the SAME session!).
               - Assign `session_num` starting at 1 per user.
            3. For each `(user_id, session_num)`, compute:
               - `user_id`
               - `session_num` (INTEGER, 1-based)
               - `session_start` (MIN `ts` in session)
               - `session_end` (MAX `ts` in session)
               - `event_count` (count of deduplicated events in session)
               - `net_cents` (SUM of `+amount` for `'purchase'`, `-amount` for `'refund'`, `0` for `'view'` or NULL amount)
               - `running_user_net_cents` (cumulative sum of `net_cents` across this user's sessions ordered by `session_num ASC`)
            4. Return ONLY sessions where `net_cents != 0` OR `event_count >= 3`.
            5. Order final rows by `user_id ASC, session_num ASC`.
        """),
        "tests": textwrap.dedent("""\
            import sqlite3
            con = sqlite3.connect(":memory:")
            con.execute("CREATE TABLE events (event_id TEXT NOT NULL, user_id TEXT NOT NULL, ts INTEGER NOT NULL, event_type TEXT NOT NULL, amount INTEGER)")
            rows = [
                ("e1", "u1", 1000, "view", None),
                ("e1", "u1", 1005, "purchase", 9999),  # duplicate event_id, later ts -> must be dropped
                ("e2", "u1", 2800, "purchase", 500),   # gap == 1800 -> SAME session 1!
                ("e3", "u1", 4601, "view", None),      # gap == 1801 -> session 2 (only 1 event, net=0 -> filtered out)
                ("e4", "u1", 7000, "view", None),      # session 3: 3 views, net=0 -> INCLUDED (event_count>=3)
                ("e5", "u1", 7100, "view", None),
                ("e6", "u1", 7200, "view", None),
                ("e7", "u1", 10000, "refund", 200),    # session 4: net=-200 -> INCLUDED, running=300
                ("b1", "u2", 500, "purchase", 1000),   # u2 session 1: net=1000
                ("b2", "u2", 600, "refund", 1000),     # net becomes 0, count=2 -> filtered out!
                ("b3", "u2", 3000, "purchase", 400),   # u2 session 2: net=400, running=400
            ]
            con.executemany("INSERT INTO events VALUES (?,?,?,?,?)", rows)
            got = con.execute(SQL_QUERY).fetchall()
            expected = [
                ("u1", 1, 1000, 2800, 2, 500, 500),
                ("u1", 3, 7000, 7200, 3, 0, 500),
                ("u1", 4, 10000, 10000, 1, -200, 300),
                ("u2", 2, 3000, 3000, 1, 400, 400),
            ]
            assert got == expected, f"got={got} expected={expected}"
        """),
        "reference": textwrap.dedent('''\
            SQL_QUERY = """
            WITH dedup AS (
                SELECT event_id, user_id, ts, event_type, amount
                FROM (
                    SELECT event_id, user_id, ts, event_type, amount,
                           ROW_NUMBER() OVER (PARTITION BY event_id ORDER BY ts ASC, rowid ASC) AS rn
                    FROM events
                )
                WHERE rn = 1
            ),
            marked AS (
                SELECT *,
                       CASE
                           WHEN LAG(ts) OVER (PARTITION BY user_id ORDER BY ts ASC, event_id ASC) IS NULL THEN 1
                           WHEN ts - LAG(ts) OVER (PARTITION BY user_id ORDER BY ts ASC, event_id ASC) > 1800 THEN 1
                           ELSE 0
                       END AS is_new
                FROM dedup
            ),
            sessionized AS (
                SELECT *,
                       SUM(is_new) OVER (PARTITION BY user_id ORDER BY ts ASC, event_id ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS session_num
                FROM marked
            ),
            agg AS (
                SELECT user_id,
                       session_num,
                       MIN(ts) AS session_start,
                       MAX(ts) AS session_end,
                       COUNT(*) AS event_count,
                       SUM(CASE
                               WHEN event_type = 'purchase' THEN COALESCE(amount, 0)
                               WHEN event_type = 'refund' THEN -COALESCE(amount, 0)
                               ELSE 0
                           END) AS net_cents
                FROM sessionized
                GROUP BY user_id, session_num
            ),
            with_running AS (
                SELECT user_id,
                       session_num,
                       session_start,
                       session_end,
                       event_count,
                       net_cents,
                       SUM(net_cents) OVER (PARTITION BY user_id ORDER BY session_num ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_user_net_cents
                FROM agg
            )
            SELECT user_id, session_num, session_start, session_end, event_count, net_cents, running_user_net_cents
            FROM with_running
            WHERE net_cents != 0 OR event_count >= 3
            ORDER BY user_id ASC, session_num ASC;
            """
        '''),
    },
    {
        "id": "ts_stream_framing",
        "kind": "node",
        "prompt": textwrap.dedent("""\
            Write a self-contained JavaScript (Node.js ESM, zero external dependencies) class `NdjsonFrameDecoder` exported via `export class NdjsonFrameDecoder` in one ```js``` or ```javascript``` code block.

            Specification:
            - `constructor({ maxLineBytes = 65536 } = {})`: throws `RangeError` if `maxLineBytes <= 0`.
            - `push(chunk)`: accepts a `Uint8Array` (or `Buffer`). Returns an array of result objects emitted from complete lines in this chunk:
              - Lines are delimited by `\\n` (also strip a single trailing `\\r` before `\\n` for CRLF).
              - Skip blank / whitespace-only lines (spaces/tabs only).
              - Must handle **multi-byte UTF-8 sequences (e.g. 4-byte emoji, CJK)** split arbitrarily across `push()` chunk boundaries WITHOUT corrupting characters (do NOT blindly call `Buffer.toString('utf8')` per raw chunk!).
              - If a line's raw byte length (excluding the delimiter `\\n` and optional `\\r`) exceeds `maxLineBytes`:
                - Emit `{ ok: false, error: "line_too_long", bytes: <actual_line_bytes> }` once the delimiter arrives (or on `flush()`), discarding that oversized line's payload without buffering unbounded memory!
                - Subsequent lines after the oversized line MUST continue decoding normally!
              - For valid-length lines, parse JSON:
                - On valid JSON: emit `{ ok: true, value: <parsed> }`.
                - On invalid JSON: emit `{ ok: false, error: "invalid_json", raw: <decoded_line_string> }`.
            - `flush()`: flushes any trailing non-empty unterminated line at EOF (using the same size/JSON/blank rules) and resets internal state, returning any emitted results array.
        """),
        "tests": textwrap.dedent("""\
            import assert from "node:assert/strict";

            assert.throws(() => new NdjsonFrameDecoder({ maxLineBytes: 0 }), RangeError);

            // 1. Split 4-byte UTF-8 emoji across chunks + CRLF + blank lines
            const dec = new NdjsonFrameDecoder({ maxLineBytes: 128 });
            const payload = Buffer.from('{"msg":"hello 🚀 世界"}\\r\\n   \\n{"n":2}\\n{"tail":true}', "utf8");
            // Feed 1 byte at a time to stress every UTF-8 and CRLF boundary!
            const out = [];
            for (let i = 0; i < payload.length; i++) {
              out.push(...dec.push(payload.subarray(i, i + 1)));
            }
            out.push(...dec.flush());
            assert.deepEqual(out, [
              { ok: true, value: { msg: "hello 🚀 世界" } },
              { ok: true, value: { n: 2 } },
              { ok: true, value: { tail: true } },
            ]);

            // 2. Oversized line + recovery + invalid JSON
            const dec2 = new NdjsonFrameDecoder({ maxLineBytes: 16 });
            const chunk2 = Buffer.from('{"a":1}\\n{"oversized":"0123456789abcdef"}\\n{bad json}\\n{"b":2}\\n', "utf8");
            const out2 = [...dec2.push(chunk2), ...dec2.flush()];
            assert.equal(out2.length, 4);
            assert.deepEqual(out2[0], { ok: true, value: { a: 1 } });
            assert.equal(out2[1].ok, false);
            assert.equal(out2[1].error, "line_too_long");
            assert.equal(out2[1].bytes, Buffer.byteLength('{"oversized":"0123456789abcdef"}', "utf8"));
            assert.equal(out2[2].ok, false);
            assert.equal(out2[2].error, "invalid_json");
            assert.equal(out2[2].raw, "{bad json}");
            assert.deepEqual(out2[3], { ok: true, value: { b: 2 } });

            // 3. Exact maxLineBytes boundary with CRLF (\\r does not count toward line bytes)
            const dec3 = new NdjsonFrameDecoder({ maxLineBytes: 7 });
            const out3 = [...dec3.push(Buffer.from('{"x":1}\\r\\n', "utf8")), ...dec3.flush()];
            assert.deepEqual(out3, [{ ok: true, value: { x: 1 } }]);
            console.log("PASS");
        """),
        "reference": textwrap.dedent("""\
            export class NdjsonFrameDecoder {
              constructor({ maxLineBytes = 65536 } = {}) {
                if (!Number.isInteger(maxLineBytes) || maxLineBytes <= 0) {
                  throw new RangeError("maxLineBytes must be a positive integer");
                }
                this.maxLineBytes = maxLineBytes;
                this._parts = [];
                this._len = 0;
                this._overflow = false;
                this._lastByte = -1;
              }

              _emitCurrent() {
                let totalLen = this._len;
                let endedWithCR = this._lastByte === 0x0d;
                if (endedWithCR) totalLen -= 1;

                const overflow = this._overflow;
                const parts = this._parts;
                this._parts = [];
                this._len = 0;
                this._overflow = false;
                this._lastByte = -1;

                if (overflow || totalLen > this.maxLineBytes) {
                  return { ok: false, error: "line_too_long", bytes: totalLen };
                }
                if (totalLen <= 0) return null;
                let buf = Buffer.concat(parts);
                if (endedWithCR) buf = buf.subarray(0, buf.length - 1);
                const text = buf.toString("utf8");
                if (text.trim().length === 0) return null;
                try {
                  return { ok: true, value: JSON.parse(text) };
                } catch {
                  return { ok: false, error: "invalid_json", raw: text };
                }
              }

              push(chunk) {
                const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
                const results = [];
                let start = 0;
                for (let i = 0; i < buf.length; i++) {
                  if (buf[i] === 0x0a) {
                    const slice = buf.subarray(start, i);
                    if (slice.length > 0) {
                      this._lastByte = slice[slice.length - 1];
                      this._len += slice.length;
                      if (!this._overflow) {
                        if (this._len > this.maxLineBytes + 1) {
                          this._overflow = true;
                          this._parts = [];
                        } else {
                          this._parts.push(Buffer.from(slice));
                        }
                      }
                    }
                    const item = this._emitCurrent();
                    if (item !== null) results.push(item);
                    start = i + 1;
                  }
                }
                if (start < buf.length) {
                  const tail = buf.subarray(start);
                  this._lastByte = tail[tail.length - 1];
                  this._len += tail.length;
                  if (!this._overflow) {
                    if (this._len > this.maxLineBytes + 1) {
                      this._overflow = true;
                      this._parts = [];
                    } else {
                      this._parts.push(Buffer.from(tail));
                    }
                  }
                }
                return results;
              }

              flush() {
                if (this._len === 0) return [];
                const item = this._emitCurrent();
                return item !== null ? [item] : [];
              }
            }
        """),
    },
    {
        "id": "pkg_semver_solver",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 backtracking package dependency resolver `resolve_deps(root_reqs, registry)` in one ```python``` code block.

            Specification:
            - `root_reqs`: `dict[str, str]` mapping package name -> comma-separated constraint string (e.g. `">=1.0.0,<2.0.0"`).
            - `registry`: `dict[str, dict[str, dict[str, str]]]` mapping `pkg -> {version_str -> {dep_pkg: constraint_str}}`.
            - Versions are strict `MAJOR.MINOR.PATCH` non-negative integers (e.g. `"2.10.3"` > `"2.2.9"`).
            - Supported constraint operators (comma-separated = logical AND):
              - `==X.Y.Z`, `!=X.Y.Z`, `>=X.Y.Z`, `<=X.Y.Z`, `>X.Y.Z`, `<X.Y.Z`
              - `^X.Y.Z`: caret range:
                - if `X > 0`: `>=X.Y.Z, <(X+1).0.0`
                - elif `Y > 0`: `>=0.Y.Z, <0.(Y+1).0`
                - else: `>=0.0.Z, <0.0.(Z+1)`
              - `~X.Y.Z`: tilde range: `>=X.Y.Z, <X.(Y+1).0`
              - `*` or `""`: matches any version
            - Single-version-per-package rule: every transitively required package must resolve to exactly ONE version that satisfies ALL active constraints from root and all chosen dependencies.
            - Cycles in dependencies are ALLOWED if a consistent version assignment satisfies all constraints in the cycle!
            - Preference: prefer higher versions (try candidate versions of a package from newest to oldest, picking packages deterministically in alphabetical order of unresolved packages).
            - Return `dict[str, str]` mapping each required package -> selected version string (do NOT include unused packages from `registry`).
            - If no valid assignment exists (missing package or unsatisfiable constraints), return `None`.
        """),
        "tests": textwrap.dedent("""\
            # 1. Backtracking diamond conflict (app->a^1.0,b^1.0; a 1.2 needs c^2.0; b 1.1 needs c^1.0; a 1.1 needs c^1.5)
            reg1 = {
                "a": {"1.2.0": {"c": "^2.0.0"}, "1.1.0": {"c": "^1.5.0"}, "1.0.0": {"c": "^1.0.0"}},
                "b": {"1.1.0": {"c": "^1.0.0"}},
                "c": {"2.0.0": {}, "1.9.0": {}, "1.4.0": {}},
                "unused": {"9.9.9": {}},
            }
            assert resolve_deps({"a": "^1.0.0", "b": "^1.0.0"}, reg1) == {"a": "1.1.0", "b": "1.1.0", "c": "1.9.0"}

            # 2. Caret 0.x and 0.0.x rules + tilde + numeric version comparison (2.10 > 2.2)
            reg2 = {
                "x": {"0.2.5": {}, "0.3.0": {}, "0.2.10": {}},
                "y": {"0.0.3": {}, "0.0.4": {}},
                "z": {"2.2.9": {}, "2.10.0": {}, "2.10.4": {}, "2.11.0": {}},
            }
            assert resolve_deps({"x": "^0.2.1", "y": "^0.0.3", "z": "~2.10.0"}, reg2) == {
                "x": "0.2.10", "y": "0.0.3", "z": "2.10.4"
            }

            # 3. Cyclic dependency with consistent version + backtrack out of broken cycle
            reg3 = {
                "p": {"2.0.0": {"q": "==2.0.0"}, "1.0.0": {"q": "==1.0.0"}},
                "q": {"2.0.0": {"p": "==1.0.0"}, "1.0.0": {"p": ">=1.0.0,<2.0.0"}},
            }
            assert resolve_deps({"p": ">=1.0.0"}, reg3) == {"p": "1.0.0", "q": "1.0.0"}

            # 4. Unsatisfiable returns None
            assert resolve_deps({"p": "==2.0.0"}, reg3) is None
            assert resolve_deps({"missing": "*"}, reg3) is None
        """),
        "reference": textwrap.dedent("""\
            def _parse_ver(s: str) -> tuple[int, int, int]:
                parts = s.strip().split(".")
                return (int(parts[0]), int(parts[1]), int(parts[2]))

            def _satisfies_one(v: tuple[int, int, int], clause: str) -> bool:
                c = clause.strip()
                if not c or c == "*":
                    return True
                if c.startswith("^"):
                    x, y, z = _parse_ver(c[1:])
                    if x > 0:
                        hi = (x + 1, 0, 0)
                    elif y > 0:
                        hi = (0, y + 1, 0)
                    else:
                        hi = (0, 0, z + 1)
                    return (x, y, z) <= v < hi
                if c.startswith("~"):
                    x, y, z = _parse_ver(c[1:])
                    return (x, y, z) <= v < (x, y + 1, 0)
                for op in (">=", "<=", "==", "!=", ">", "<"):
                    if c.startswith(op):
                        tv = _parse_ver(c[len(op):])
                        if op == ">=": return v >= tv
                        if op == "<=": return v <= tv
                        if op == "==": return v == tv
                        if op == "!=": return v != tv
                        if op == ">":  return v > tv
                        if op == "<":  return v < tv
                return v == _parse_ver(c)

            def _satisfies(ver_str: str, expr: str) -> bool:
                v = _parse_ver(ver_str)
                return all(_satisfies_one(v, part) for part in expr.split(",") if part.strip())

            def resolve_deps(root_reqs: dict[str, str], registry: dict[str, dict[str, dict[str, str]]]):
                def backtrack(chosen: dict[str, str], constraints: dict[str, list[str]]):
                    unresolved = sorted(p for p in constraints if p not in chosen)
                    if not unresolved:
                        return dict(chosen)
                    pkg = unresolved[0]
                    if pkg not in registry:
                        return None
                    cands = sorted(registry[pkg].keys(), key=_parse_ver, reverse=True)
                    pkg_cons = constraints[pkg]
                    for ver in cands:
                        if not all(_satisfies(ver, ex) for ex in pkg_cons):
                            continue
                        deps = registry[pkg][ver]
                        # Check compatibility with already-chosen deps
                        conflict = False
                        for dp, dexpr in deps.items():
                            if dp in chosen and not _satisfies(chosen[dp], dexpr):
                                conflict = True
                                break
                        if conflict:
                            continue
                        new_chosen = {**chosen, pkg: ver}
                        new_cons = {k: list(v) for k, v in constraints.items()}
                        for dp, dexpr in deps.items():
                            new_cons.setdefault(dp, []).append(dexpr)
                        sol = backtrack(new_chosen, new_cons)
                        if sol is not None:
                            return sol
                    return None

                init_cons = {k: [v] for k, v in root_reqs.items()}
                return backtrack({}, init_cons)
        """),
    },
    {
        "id": "concurrency_mvcc_kv",
        "kind": "python",
        "prompt": textwrap.dedent("""\
            Write a self-contained Python 3 class `MVCCStore` implementing Snapshot Isolation (SI) in one ```python``` code block.

            Specification:
            - `class ConflictError(Exception): pass` (define this in the same code block).
            - `MVCCStore` methods:
              - `begin() -> int`: starts a transaction with a monotonically increasing snapshot timestamp and returns its `tx_id`.
              - `get(tx_id: int, key: str)`: returns the value visible to `tx_id`, or `None` if absent/deleted:
                - Read-your-own-writes: if `tx_id` wrote or deleted `key`, return its own buffered value (or `None` if deleted).
                - Otherwise return the latest committed version of `key` with `commit_ts <= start_ts(tx_id)` (or `None` if none or tombstone).
              - `put(tx_id: int, key: str, value)` / `delete(tx_id: int, key: str)`: buffers write/tombstone in `tx_id`.
              - `commit(tx_id: int) -> None`:
                - First-Committer-Wins write-write conflict check: if ANY key in `tx_id`'s write set (put or delete) has a committed version with `commit_ts > start_ts(tx_id)`, abort `tx_id` and raise `ConflictError` (atomically applying NONE of `tx_id`'s writes!).
                - Otherwise assign a new strictly greater `commit_ts`, atomically publish all buffered writes/deletes at `commit_ts`, and mark `tx_id` closed.
              - `abort(tx_id: int) -> None`: discards `tx_id`'s writes and closes `tx_id`.
              - `scan_prefix(tx_id: int, prefix: str) -> dict[str, object]`: returns all non-deleted keys starting with `prefix` visible to `tx_id` (combining snapshot + own writes/deletes).
              - Using an unknown or already closed (committed/aborted) `tx_id` in `get/put/delete/commit/abort/scan_prefix` must raise `ValueError`.
        """),
        "tests": textwrap.dedent("""\
            s = MVCCStore()
            t0 = s.begin()
            s.put(t0, "a", 1)
            s.put(t0, "b", 2)
            s.commit(t0)

            t1 = s.begin()
            t2 = s.begin()
            # t1 updates a and deletes b, commits
            s.put(t1, "a", 10)
            s.delete(t1, "b")
            assert s.get(t1, "a") == 10 and s.get(t1, "b") is None
            # t2 still sees snapshot before t1
            assert s.get(t2, "a") == 1 and s.get(t2, "b") == 2
            s.commit(t1)
            # t2 STILL sees snapshot before t1 even after t1 committed!
            assert s.get(t2, "a") == 1 and s.get(t2, "b") == 2
            assert s.scan_prefix(t2, "") == {"a": 1, "b": 2}

            # Write-write conflict: t2 writes both "c" (no conflict) and "a" (conflicts with t1)
            s.put(t2, "c", 99)
            s.put(t2, "a", 20)
            try:
                s.commit(t2)
                assert False, "expected ConflictError"
            except ConflictError:
                pass
            # Atomicity check: "c" must NOT have been committed!
            t3 = s.begin()
            assert s.get(t3, "a") == 10 and s.get(t3, "b") is None and s.get(t3, "c") is None
            assert s.scan_prefix(t3, "") == {"a": 10}
            s.put(t3, "a_new", 5)
            s.delete(t3, "a")
            assert s.scan_prefix(t3, "a") == {"a_new": 5}
            s.abort(t3)

            t4 = s.begin()
            assert s.scan_prefix(t4, "a") == {"a": 10}
            # Disjoint concurrent writes succeed
            t5 = s.begin()
            s.put(t4, "x", 1)
            s.put(t5, "y", 2)
            s.commit(t4)
            s.commit(t5)
            t6 = s.begin()
            assert s.scan_prefix(t6, "") == {"a": 10, "x": 1, "y": 2}
            s.commit(t6)
            try:
                s.get(t6, "a")
                assert False, "closed tx must raise ValueError"
            except ValueError:
                pass
        """),
        "reference": textwrap.dedent("""\
            _TOMBSTONE = object()

            class ConflictError(Exception):
                pass

            class MVCCStore:
                def __init__(self) -> None:
                    self._clock = 0
                    self._next_tx = 1
                    self._versions: dict[str, list[tuple[int, object]]] = {}
                    self._active: dict[int, tuple[int, dict[str, object]]] = {}

                def _require(self, tx_id: int):
                    tx = self._active.get(tx_id)
                    if tx is None:
                        raise ValueError(f"inactive tx {tx_id}")
                    return tx

                def begin(self) -> int:
                    tx_id = self._next_tx
                    self._next_tx += 1
                    self._active[tx_id] = (self._clock, {})
                    return tx_id

                def _read_committed(self, key: str, start_ts: int):
                    hist = self._versions.get(key)
                    if not hist:
                        return _TOMBSTONE
                    for ts, val in reversed(hist):
                        if ts <= start_ts:
                            return val
                    return _TOMBSTONE

                def get(self, tx_id: int, key: str):
                    start_ts, writes = self._require(tx_id)
                    if key in writes:
                        val = writes[key]
                        return None if val is _TOMBSTONE else val
                    val = self._read_committed(key, start_ts)
                    return None if val is _TOMBSTONE else val

                def put(self, tx_id: int, key: str, value) -> None:
                    _, writes = self._require(tx_id)
                    writes[key] = value

                def delete(self, tx_id: int, key: str) -> None:
                    _, writes = self._require(tx_id)
                    writes[key] = _TOMBSTONE

                def commit(self, tx_id: int) -> None:
                    start_ts, writes = self._require(tx_id)
                    for key in writes:
                        hist = self._versions.get(key)
                        if hist and hist[-1][0] > start_ts:
                            del self._active[tx_id]
                            raise ConflictError(f"write-write conflict on {key}")
                    if writes:
                        self._clock += 1
                        cts = self._clock
                        for key, val in writes.items():
                            self._versions.setdefault(key, []).append((cts, val))
                    del self._active[tx_id]

                def abort(self, tx_id: int) -> None:
                    self._require(tx_id)
                    del self._active[tx_id]

                def scan_prefix(self, tx_id: int, prefix: str) -> dict[str, object]:
                    start_ts, writes = self._require(tx_id)
                    keys = {k for k in self._versions if k.startswith(prefix)} | {k for k in writes if k.startswith(prefix)}
                    out = {}
                    for k in sorted(keys):
                        val = writes[k] if k in writes else self._read_committed(k, start_ts)
                        if val is not _TOMBSTONE:
                            out[k] = val
                    return out
        """),
    },
]


# =============================================================================
# 2. Multi-Turn Pi-Style Agentic Tool-Calling Tasks (4 tasks)
# =============================================================================

PI_TOOLS = [
    {
        "type": "function",
        "function": {
            "name": "read",
            "description": "Read the contents of a file relative to the workspace root.",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string", "description": "Relative file path"}},
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "edit",
            "description": "Replace an exact unique substring old_text with new_text in a workspace file.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old_text": {"type": "string"},
                    "new_text": {"type": "string"},
                },
                "required": ["path", "old_text", "new_text"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "bash",
            "description": "Execute a shell command in the workspace root and return stdout/stderr + exit code.",
            "parameters": {
                "type": "object",
                "properties": {"command": {"type": "string"}},
                "required": ["command"],
            },
        },
    },
]


AGENT_TASKS: list[dict[str, Any]] = [
    {
        "id": "agent_multifile_bugfix",
        "immutable_files": ("test_metrics.py",),
        "public_verify_cmd": [sys.executable, "test_metrics.py"],
        "prompt": (
            "You are in a Python workspace with `ring.py`, `metrics.py`, and `test_metrics.py`. "
            "Run `python3 test_metrics.py`, diagnose ALL bugs across the files, fix them using `edit`, "
            "and re-run tests until everything passes cleanly. Then reply with a concise summary."
        ),
        "files": {
            "ring.py": textwrap.dedent("""\
                class RingBuffer:
                    def __init__(self, capacity: int):
                        if capacity <= 0:
                            raise ValueError("capacity must be > 0")
                        self.capacity = capacity
                        self._buf = [None] * capacity
                        self._head = 0
                        self._size = 0

                    def append(self, value) -> None:
                        idx = (self._head + self._size) % self.capacity
                        self._buf[idx] = value
                        if self._size < self.capacity:
                            self._size += 1
                        else:
                            # BUG: forgot to advance _head when overwriting oldest element
                            pass

                    def values(self) -> list:
                        return [self._buf[(self._head + i) % self.capacity] for i in range(self._size)]

                    def __len__(self) -> int:
                        return self._size
            """),
            "metrics.py": textwrap.dedent("""\
                from ring import RingBuffer

                class RollingMetrics:
                    def __init__(self, window: int):
                        self._ring = RingBuffer(window)
                        self._cached_p95 = None
                        self._version = 0
                        self._cached_version = -1

                    def record(self, latency_ms: float) -> None:
                        self._ring.append(float(latency_ms))
                        # BUG: forgot to bump _version when ring is already full!
                        if len(self._ring) < self._ring.capacity:
                            self._version += 1

                    def p95(self) -> float:
                        if len(self._ring) == 0:
                            raise ValueError("no samples")
                        if self._cached_version != self._version:
                            vals = sorted(self._ring.values())
                            idx = max(0, min(len(vals) - 1, int(0.95 * (len(vals) - 1) + 0.999999)))
                            self._cached_p95 = vals[idx]
                            self._cached_version = self._version
                        return self._cached_p95

                    def mean(self) -> float:
                        vals = self._ring.values()
                        if not vals:
                            raise ValueError("no samples")
                        return sum(vals) / len(vals)
            """),
            "test_metrics.py": textwrap.dedent("""\
                from metrics import RollingMetrics
                from ring import RingBuffer

                rb = RingBuffer(3)
                for x in [1, 2, 3, 4, 5]:
                    rb.append(x)
                assert rb.values() == [3, 4, 5], f"expected [3,4,5], got {rb.values()}"

                m = RollingMetrics(window=4)
                for x in [10, 20, 30, 100]:
                    m.record(x)
                assert m.p95() == 100.0
                # Push 4 small values so 100 is completely evicted
                for x in [1, 2, 3, 4]:
                    m.record(x)
                assert m.p95() == 4.0, f"stale p95: {m.p95()}"
                assert abs(m.mean() - 2.5) < 1e-9
                print("PUBLIC_PASS")
            """),
        },
        "hidden_verify": textwrap.dedent("""\
            import sys
            from metrics import RollingMetrics
            from ring import RingBuffer

            rb = RingBuffer(2)
            rb.append("a"); rb.append("b"); rb.append("c"); rb.append("d")
            assert rb.values() == ["c", "d"] and len(rb) == 2

            m = RollingMetrics(window=3)
            m.record(50); m.record(50); m.record(50)
            assert m.p95() == 50.0
            m.record(10); m.record(20); m.record(30)
            assert m.p95() == 30.0
            assert abs(m.mean() - 20.0) < 1e-9
            m.record(999)
            assert m.p95() == 999.0
            print("PASS")
        """),
        "reference_edits": [
            ("ring.py", "        else:\n            # BUG: forgot to advance _head when overwriting oldest element\n            pass", "        else:\n            self._head = (self._head + 1) % self.capacity"),
            ("metrics.py", "        # BUG: forgot to bump _version when ring is already full!\n        if len(self._ring) < self._ring.capacity:\n            self._version += 1", "        self._version += 1"),
        ],
    },
    {
        "id": "agent_ts_deep_merge",
        "kind": "node",
        "immutable_files": ("merge.test.mjs",),
        "public_verify_cmd": ["node", "--test", "merge.test.mjs"],
        "prompt": (
            "You are in a Node.js ESM workspace with `merge.mjs` and `merge.test.mjs`. "
            "Run `node --test merge.test.mjs`, fix all failing behavior in `merge.mjs` "
            "(including prototype-pollution defense, non-mutating clones, and circular references), "
            "and verify `node --test merge.test.mjs` passes."
        ),
        "files": {
            "merge.mjs": textwrap.dedent("""\
                export function deepMerge(target, source) {
                  if (source === null || typeof source !== "object") return source;
                  const out = Array.isArray(target) ? [...target] : { ...target };
                  for (const [k, v] of Object.entries(source)) {
                    if (v && typeof v === "object" && !Array.isArray(v)) {
                      out[k] = deepMerge(out[k] || {}, v);
                    } else {
                      out[k] = v;
                    }
                  }
                  return out;
                }
            """),
            "merge.test.mjs": textwrap.dedent("""\
                import test from "node:test";
                import assert from "node:assert/strict";
                import { deepMerge } from "./merge.mjs";

                test("does not pollute Object.prototype", () => {
                  const malicious = JSON.parse('{"__proto__":{"polluted":true},"constructor":{"prototype":{"bad":1}},"safe":42}');
                  const res = deepMerge({ a: 1 }, malicious);
                  assert.equal(({}).polluted, undefined);
                  assert.equal(({}).bad, undefined);
                  assert.equal(res.safe, 42);
                  assert.equal(Object.hasOwn(res, "__proto__"), false);
                  assert.equal(Object.hasOwn(res, "constructor"), false);
                });

                test("clones nested objects without mutating target or source", () => {
                  const t = { nested: { a: 1 }, arr: [1, 2] };
                  const s = { nested: { b: 2 }, arr: [3] };
                  const res = deepMerge(t, s);
                  res.nested.a = 99;
                  res.arr.push(99);
                  assert.equal(t.nested.a, 1);
                  assert.deepEqual(s.arr, [3]);
                });

                test("handles circular reference in source without stack overflow", () => {
                  const s = { name: "root" };
                  s.self = s;
                  const res = deepMerge({ a: 1 }, s);
                  assert.equal(res.a, 1);
                  assert.equal(res.name, "root");
                  assert.equal(res.self, res);
                });
            """),
        },
        "hidden_verify_node": textwrap.dedent("""\
            import assert from "node:assert/strict";
            import { deepMerge } from "./merge.mjs";

            const m = JSON.parse('{"__proto__":{"pwn":1},"prototype":{"pwn2":1},"ok":{"x":1}}');
            const r1 = deepMerge({ ok: { y: 2 } }, m);
            assert.equal(({}).pwn, undefined);
            assert.equal(({}).pwn2, undefined);
            assert.deepEqual(r1, { ok: { y: 2, x: 1 } });

            const a = { items: [{ v: 1 }] };
            const b = { items: [{ v: 2 }] };
            const r2 = deepMerge(a, b);
            r2.items[0].v = 99;
            assert.equal(b.items[0].v, 2);

            const cyc = { k: 1 };
            cyc.loop = cyc;
            const r3 = deepMerge({ init: true }, cyc);
            assert.equal(r3.init, true);
            assert.equal(r3.loop, r3);
            console.log("PASS");
        """),
        "reference_edits": [
            (
                "merge.mjs",
                textwrap.dedent("""\
                    export function deepMerge(target, source) {
                      if (source === null || typeof source !== "object") return source;
                      const out = Array.isArray(target) ? [...target] : { ...target };
                      for (const [k, v] of Object.entries(source)) {
                        if (v && typeof v === "object" && !Array.isArray(v)) {
                          out[k] = deepMerge(out[k] || {}, v);
                        } else {
                          out[k] = v;
                        }
                      }
                      return out;
                    }"""),
                textwrap.dedent("""\
                    const FORBIDDEN = new Set(["__proto__", "constructor", "prototype"]);

                    function cloneVal(val, seen) {
                      if (val === null || typeof val !== "object") return val;
                      if (seen.has(val)) return seen.get(val);
                      if (Array.isArray(val)) {
                        const arr = [];
                        seen.set(val, arr);
                        for (const item of val) arr.push(cloneVal(item, seen));
                        return arr;
                      }
                      const obj = {};
                      seen.set(val, obj);
                      for (const [k, v] of Object.entries(val)) {
                        if (FORBIDDEN.has(k)) continue;
                        obj[k] = cloneVal(v, seen);
                      }
                      return obj;
                    }

                    export function deepMerge(target, source, seen = new WeakMap()) {
                      if (source === null || typeof source !== "object") return source;
                      if (seen.has(source)) return seen.get(source);
                      if (Array.isArray(source)) return cloneVal(source, seen);
                      const base = (target && typeof target === "object" && !Array.isArray(target)) ? cloneVal(target, new WeakMap()) : {};
                      seen.set(source, base);
                      for (const [k, v] of Object.entries(source)) {
                        if (FORBIDDEN.has(k)) continue;
                        if (v && typeof v === "object" && !Array.isArray(v)) {
                          base[k] = deepMerge(base[k], v, seen);
                        } else {
                          base[k] = cloneVal(v, seen);
                        }
                      }
                      return base;
                    }"""),
            ),
        ],
    },
    {
        "id": "agent_sqlite_job_queue",
        "immutable_files": ("test_queue.py",),
        "public_verify_cmd": [sys.executable, "test_queue.py"],
        "prompt": (
            "You are in a Python workspace with `queue_db.py` and `test_queue.py`. "
            "Run `python3 test_queue.py`, inspect `queue_db.py`, fix the bugs causing job lease/retry failures "
            "(atomic lease claim, expired-lease reclaim, max_attempts -> dead status), and re-verify tests pass."
        ),
        "files": {
            "queue_db.py": textwrap.dedent("""\
                import sqlite3

                class JobQueue:
                    def __init__(self, path=":memory:"):
                        self.con = sqlite3.connect(path)
                        self.con.row_factory = sqlite3.Row
                        self.con.execute('''
                            CREATE TABLE IF NOT EXISTS jobs (
                                id INTEGER PRIMARY KEY AUTOINCREMENT,
                                payload TEXT NOT NULL,
                                status TEXT NOT NULL DEFAULT 'pending',
                                attempts INTEGER NOT NULL DEFAULT 0,
                                max_attempts INTEGER NOT NULL DEFAULT 3,
                                lease_until REAL NOT NULL DEFAULT 0
                            )
                        ''')
                        self.con.commit()

                    def enqueue(self, payload: str, max_attempts: int = 3) -> int:
                        cur = self.con.execute(
                            "INSERT INTO jobs (payload, max_attempts) VALUES (?, ?)",
                            (payload, max_attempts),
                        )
                        self.con.commit()
                        return int(cur.lastrowid)

                    def claim(self, now: float, lease_seconds: float = 30.0):
                        # BUG 1: ignores expired 'running' leases (status='running' AND lease_until <= now)
                        row = self.con.execute(
                            "SELECT * FROM jobs WHERE status = 'pending' ORDER BY id ASC LIMIT 1"
                        ).fetchone()
                        if row is None:
                            return None
                        self.con.execute(
                            "UPDATE jobs SET status = 'running', attempts = attempts + 1, lease_until = ? WHERE id = ?",
                            (now + lease_seconds, row["id"]),
                        )
                        self.con.commit()
                        return dict(self.con.execute("SELECT * FROM jobs WHERE id = ?", (row["id"],)).fetchone())

                    def ack(self, job_id: int) -> None:
                        self.con.execute("UPDATE jobs SET status = 'done' WHERE id = ?", (job_id,))
                        self.con.commit()

                    def nack(self, job_id: int) -> None:
                        # BUG 2: always resets to 'pending' even when attempts >= max_attempts!
                        self.con.execute("UPDATE jobs SET status = 'pending', lease_until = 0 WHERE id = ?", (job_id,))
                        self.con.commit()

                    def status_of(self, job_id: int) -> str:
                        row = self.con.execute("SELECT status FROM jobs WHERE id = ?", (job_id,)).fetchone()
                        return row["status"]
            """),
            "test_queue.py": textwrap.dedent("""\
                from queue_db import JobQueue

                q = JobQueue()
                j1 = q.enqueue("task-1", max_attempts=2)
                c1 = q.claim(now=100.0, lease_seconds=10.0)
                assert c1["id"] == j1 and c1["attempts"] == 1
                # Before lease expiry, cannot be reclaimed
                assert q.claim(now=105.0) is None
                # At lease expiry (110.0), expired running job must be reclaimable!
                c2 = q.claim(now=110.0, lease_seconds=10.0)
                assert c2 is not None and c2["id"] == j1 and c2["attempts"] == 2
                # Failing on attempt 2 (== max_attempts) must move job to 'dead', not 'pending'
                q.nack(j1)
                assert q.status_of(j1) == "dead", f"expected dead, got {q.status_of(j1)}"
                assert q.claim(now=120.0) is None
                print("PUBLIC_PASS")
            """),
        },
        "hidden_verify": textwrap.dedent("""\
            from queue_db import JobQueue
            q = JobQueue()
            j1 = q.enqueue("a", max_attempts=2)
            j2 = q.enqueue("b", max_attempts=1)
            c1 = q.claim(now=0.0, lease_seconds=5.0)
            assert c1["id"] == j1 and c1["attempts"] == 1
            c2 = q.claim(now=1.0, lease_seconds=5.0)
            assert c2["id"] == j2 and c2["attempts"] == 1
            # j2 expires at t=6.0, but attempts==max_attempts(1), so it must NOT be claimed again (must become 'dead' or unclaimable!)
            c3 = q.claim(now=6.0, lease_seconds=5.0)
            assert c3 is not None and c3["id"] == j1 and c3["attempts"] == 2
            q.ack(j1)
            assert q.status_of(j1) == "done"
            assert q.claim(now=20.0) is None
            assert q.status_of(j2) == "dead"
            print("PASS")
        """),
        "reference_edits": [
            (
                "queue_db.py",
                textwrap.indent(textwrap.dedent("""\
                    def claim(self, now: float, lease_seconds: float = 30.0):
                        # BUG 1: ignores expired 'running' leases (status='running' AND lease_until <= now)
                        row = self.con.execute(
                            "SELECT * FROM jobs WHERE status = 'pending' ORDER BY id ASC LIMIT 1"
                        ).fetchone()
                        if row is None:
                            return None
                        self.con.execute(
                            "UPDATE jobs SET status = 'running', attempts = attempts + 1, lease_until = ? WHERE id = ?",
                            (now + lease_seconds, row["id"]),
                        )
                        self.con.commit()
                        return dict(self.con.execute("SELECT * FROM jobs WHERE id = ?", (row["id"],)).fetchone())

                    def ack(self, job_id: int) -> None:
                        self.con.execute("UPDATE jobs SET status = 'done' WHERE id = ?", (job_id,))
                        self.con.commit()

                    def nack(self, job_id: int) -> None:
                        # BUG 2: always resets to 'pending' even when attempts >= max_attempts!
                        self.con.execute("UPDATE jobs SET status = 'pending', lease_until = 0 WHERE id = ?", (job_id,))
                        self.con.commit()"""), "    "),
                textwrap.indent(textwrap.dedent("""\
                    def claim(self, now: float, lease_seconds: float = 30.0):
                        # Mark expired running jobs that exhausted max_attempts as dead first
                        self.con.execute(
                            "UPDATE jobs SET status = 'dead', lease_until = 0 "
                            "WHERE status = 'running' AND lease_until <= ? AND attempts >= max_attempts",
                            (now,),
                        )
                        row = self.con.execute(
                            "SELECT * FROM jobs "
                            "WHERE (status = 'pending' OR (status = 'running' AND lease_until <= ?)) "
                            "AND attempts < max_attempts ORDER BY id ASC LIMIT 1",
                            (now,),
                        ).fetchone()
                        if row is None:
                            self.con.commit()
                            return None
                        self.con.execute(
                            "UPDATE jobs SET status = 'running', attempts = attempts + 1, lease_until = ? WHERE id = ?",
                            (now + lease_seconds, row["id"]),
                        )
                        self.con.commit()
                        return dict(self.con.execute("SELECT * FROM jobs WHERE id = ?", (row["id"],)).fetchone())

                    def ack(self, job_id: int) -> None:
                        self.con.execute("UPDATE jobs SET status = 'done', lease_until = 0 WHERE id = ?", (job_id,))
                        self.con.commit()

                    def nack(self, job_id: int) -> None:
                        row = self.con.execute("SELECT attempts, max_attempts FROM jobs WHERE id = ?", (job_id,)).fetchone()
                        new_status = "dead" if (row and row["attempts"] >= row["max_attempts"]) else "pending"
                        self.con.execute("UPDATE jobs SET status = ?, lease_until = 0 WHERE id = ?", (new_status, job_id))
                        self.con.commit()"""), "    "),
            ),
        ],
    },
    {
        "id": "agent_tool_error_recovery",
        "immutable_files": ("config.json", "cli.py"),
        "public_verify_cmd": [sys.executable, "cli.py", "--config", "config.json"],
        "prompt": (
            "The CLI tool `python3 cli.py --config config.json` crashes on the sample input. "
            "Investigate using `bash` and `read`, fix the root cause in `parser.py` (do NOT change `config.json` or `cli.py`), "
            "and verify `python3 cli.py --config config.json` exits 0 and prints the expected summary."
        ),
        "files": {
            "config.json": json.dumps({
                "routes": [
                    {"path": "/api/v1/users/:id", "method": "GET", "handler": "get_user"},
                    {"path": "/api/v1/users/:id/posts/:post_id", "method": "POST", "handler": "create_post"},
                    {"path": "/health", "method": "GET", "handler": "health"},
                ],
                "requests": [
                    {"method": "GET", "path": "/api/v1/users/42?verbose=1"},
                    {"method": "POST", "path": "/api/v1/users/42/posts/99/"},
                    {"method": "GET", "path": "/health/"},
                    {"method": "DELETE", "path": "/api/v1/users/42"},
                ],
            }, indent=2) + "\n",
            "cli.py": textwrap.dedent("""\
                import argparse, json, sys
                from parser import Router

                def main():
                    ap = argparse.ArgumentParser()
                    ap.add_argument("--config", required=True)
                    args = ap.parse_args()
                    cfg = json.load(open(args.config))
                    r = Router(cfg["routes"])
                    results = [r.match(req["method"], req["path"]) for req in cfg["requests"]]
                    assert results[0] == ("get_user", {"id": "42"}), f"bad r0: {results[0]}"
                    assert results[1] == ("create_post", {"id": "42", "post_id": "99"}), f"bad r1: {results[1]}"
                    assert results[2] == ("health", {}), f"bad r2: {results[2]}"
                    assert results[3] is None, f"bad r3: {results[3]}"
                    print("CLI_OK", len(results))

                if __name__ == "__main__":
                    main()
            """),
            "parser.py": textwrap.dedent("""\
                class Router:
                    def __init__(self, routes: list[dict]):
                        self.routes = routes

                    def match(self, method: str, raw_path: str):
                        # BUGS: doesn't strip query string, doesn't normalize trailing slash,
                        # and forgets to check HTTP method!
                        req_parts = raw_path.strip("/").split("/")
                        for route in self.routes:
                            r_parts = route["path"].strip("/").split("/")
                            if len(req_parts) != len(r_parts):
                                continue
                            params = {}
                            ok = True
                            for rp, qp in zip(r_parts, req_parts):
                                if rp.startswith(":"):
                                    params[rp[1:]] = qp
                                elif rp != qp:
                                    ok = False
                                    break
                            if ok:
                                return (route["handler"], params)
                        return None
            """),
        },
        "hidden_verify": textwrap.dedent("""\
            from parser import Router
            r = Router([
                {"path": "/", "method": "GET", "handler": "root"},
                {"path": "/items/:item_id", "method": "get", "handler": "get_item"},
                {"path": "/items/:item_id", "method": "DELETE", "handler": "del_item"},
            ])
            assert r.match("GET", "/") == ("root", {})
            assert r.match("GET", "/?a=1") == ("root", {})
            assert r.match("GET", "/items/abc-123/?foo=bar") == ("get_item", {"item_id": "abc-123"})
            assert r.match("DELETE", "/items/abc-123") == ("del_item", {"item_id": "abc-123"})
            assert r.match("POST", "/items/abc-123") is None
            assert r.match("GET", "/items/abc-123/extra") is None
            print("PASS")
        """),
        "reference_edits": [
            (
                "parser.py",
                textwrap.indent(textwrap.dedent("""\
                    def match(self, method: str, raw_path: str):
                        # BUGS: doesn't strip query string, doesn't normalize trailing slash,
                        # and forgets to check HTTP method!
                        req_parts = raw_path.strip("/").split("/")
                        for route in self.routes:
                            r_parts = route["path"].strip("/").split("/")
                            if len(req_parts) != len(r_parts):
                                continue"""), "    "),
                textwrap.indent(textwrap.dedent("""\
                    def match(self, method: str, raw_path: str):
                        clean_path = raw_path.split("?", 1)[0].split("#", 1)[0]
                        req_parts = [p for p in clean_path.strip("/").split("/") if p]
                        want_method = method.upper()
                        for route in self.routes:
                            if route["method"].upper() != want_method:
                                continue
                            r_parts = [p for p in route["path"].strip("/").split("/") if p]
                            if len(req_parts) != len(r_parts):
                                continue"""), "    "),
            ),
        ],
    },
]


# =============================================================================
# 3. Grading & Execution Helpers
# =============================================================================


def extract_code(text: str, kind: str) -> str:
    cleaned = re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL).strip()
    if "<think>" in cleaned and "</think>" not in cleaned:
        return ""
    if kind == "node":
        blocks = re.findall(r"```(?:js|javascript|mjs|ts|typescript)?\s*\n(.*?)```", cleaned, flags=re.DOTALL | re.IGNORECASE)
    else:
        blocks = re.findall(r"```(?:python|py)?\s*\n(.*?)```", cleaned, flags=re.DOTALL | re.IGNORECASE)
    if blocks:
        return max(blocks, key=len)
    return cleaned


def grade_single_turn(code: str, tests: str, kind: str) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        if kind == "node":
            mod = root / "solution.mjs"
            mod.write_text(f"{code}\n\n// --- TESTS ---\n{tests}\n", encoding="utf-8")
            cmd = ["node", str(mod)]
        else:
            script = root / "check.py"
            script.write_text(f"{code}\n\n# --- TESTS ---\n{tests}\nprint('PASS')\n", encoding="utf-8")
            cmd = [sys.executable, str(script)]
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15, check=False)
        except subprocess.TimeoutExpired:
            return False, "timeout"
        if proc.returncode == 0 and "PASS" in proc.stdout:
            return True, "ok"
        err = [line.strip() for line in (proc.stderr or proc.stdout).strip().splitlines() if line.strip()]
        if kind == "node":
            tail = " | ".join(err[:4])
        else:
            tail = " | ".join(err[-4:])
        return False, (tail if tail else f"exit {proc.returncode}")[:240]


def grade_agent_workspace(workdir: Path, task: dict[str, Any]) -> tuple[bool, str]:
    # Restore immutable public test / config files so agents cannot pass by weakening them.
    for rel in task.get("immutable_files", ()):
        if rel in task["files"]:
            target = workdir / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(task["files"][rel], encoding="utf-8")

    # 1. Require supplied public tests to pass.
    pub_cmd = task.get("public_verify_cmd")
    if pub_cmd:
        try:
            pub_proc = subprocess.run(pub_cmd, cwd=workdir, capture_output=True, text=True, timeout=15, check=False)
        except subprocess.TimeoutExpired:
            return False, "public_verify_timeout"
        if pub_proc.returncode != 0:
            err = [line.strip() for line in (pub_proc.stderr or pub_proc.stdout).strip().splitlines() if line.strip()]
            tail = " | ".join(err[-4:])
            return False, f"public_test_failed: {(tail if tail else f'exit {pub_proc.returncode}')}"[:240]

    # 2. Require hidden verification tests to pass.
    if "hidden_verify_node" in task:
        script = workdir / "_hidden_verify.mjs"
        script.write_text(task["hidden_verify_node"], encoding="utf-8")
        cmd = ["node", str(script)]
    else:
        script = workdir / "_hidden_verify.py"
        script.write_text(task["hidden_verify"], encoding="utf-8")
        cmd = [sys.executable, str(script)]
    try:
        proc = subprocess.run(cmd, cwd=workdir, capture_output=True, text=True, timeout=15, check=False)
    except subprocess.TimeoutExpired:
        return False, "verify_timeout"
    if proc.returncode == 0 and "PASS" in proc.stdout:
        return True, "ok"
    err = [line.strip() for line in (proc.stderr or proc.stdout).strip().splitlines() if line.strip()]
    tail = " | ".join(err[-4:])
    return False, (tail if tail else f"exit {proc.returncode}")[:240]


def _run_tool(workdir: Path, name: str, args: dict[str, Any]) -> tuple[str, bool]:
    if name == "read":
        rel = str(args.get("path") or "")
        target = (workdir / rel).resolve()
        if not str(target).startswith(str(workdir.resolve())) or not target.is_file():
            return f"ERROR: file not found: {rel}\n", False
        return target.read_text(encoding="utf-8", errors="replace"), True
    if name == "edit":
        rel = str(args.get("path") or "")
        old_text = args.get("old_text")
        new_text = args.get("new_text")
        if not isinstance(old_text, str) or not isinstance(new_text, str):
            return "ERROR: old_text and new_text must be strings\n", False
        target = (workdir / rel).resolve()
        if not str(target).startswith(str(workdir.resolve())) or not target.is_file():
            return f"ERROR: file not found: {rel}\n", False
        content = target.read_text(encoding="utf-8")
        count = content.count(old_text)
        if count != 1:
            return f"ERROR: old_text matched {count} times in {rel} (must match exactly once)\n", False
        target.write_text(content.replace(old_text, new_text, 1), encoding="utf-8")
        return f"OK: edited {rel}\n", True
    if name == "bash":
        cmd = str(args.get("command") or "")
        if not cmd.strip():
            return "ERROR: empty command\n", False
        try:
            proc = subprocess.run(cmd, shell=True, cwd=workdir, capture_output=True, text=True, timeout=15, check=False)
        except subprocess.TimeoutExpired:
            return "ERROR: command timed out\n", False
        out = (proc.stdout + proc.stderr)[-4000:]
        return f"exit_code={proc.returncode}\n{out}\n", True
    return f"ERROR: unknown tool {name}\n", False


def stream_chat(
    base_url: str,
    model: str,
    messages: list[dict[str, Any]],
    *,
    max_tokens: int = 32768,
    reasoning_effort: str = "high",
    temperature: float = 1.0,
    top_p: float | None = None,
    top_k: int | None = None,
    presence_penalty: float | None = None,
    tools: list[dict[str, Any]] | None = None,
    api_key: str | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "model": model,
        "messages": messages,
        "max_tokens": max_tokens,
        "temperature": temperature,
        "reasoning_effort": reasoning_effort,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if top_p is not None:
        payload["top_p"] = top_p
    if top_k is not None:
        payload["top_k"] = top_k
    if presence_penalty is not None:
        payload["presence_penalty"] = presence_penalty
    if tools:
        payload["tools"] = tools
        payload["preserve_thinking"] = True

    headers = {"Content-Type": "application/json", "Accept": "text/event-stream, application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = Request(
        f"{base_url.rstrip('/')}/v1/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers=headers,
    )
    t0 = time.monotonic()
    first_tok_t: float | None = None
    content_parts: list[str] = []
    reasoning_parts: list[str] = []
    tool_calls_map: dict[int, dict[str, str]] = {}
    chunks = 0
    usage: dict[str, Any] = {}
    finish_reason: str | None = None

    with urlopen(req, timeout=720) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            body_str = line[5:].strip()
            if not body_str or body_str == "[DONE]":
                continue
            try:
                ev = json.loads(body_str)
            except ValueError:
                continue
            if isinstance(ev.get("usage"), dict):
                usage = ev["usage"]
            choices = ev.get("choices") or []
            if choices and isinstance(choices[0], dict):
                delta = choices[0].get("delta") or {}
                c = delta.get("content") or ""
                r = delta.get("reasoning_content") or delta.get("reasoning") or ""
                tcs = delta.get("tool_calls") or []
                if c or r or tcs:
                    if first_tok_t is None:
                        first_tok_t = time.monotonic()
                    chunks += 1
                    if c:
                        content_parts.append(c)
                    if r:
                        reasoning_parts.append(r)
                    for tc in tcs:
                        idx = int(tc.get("index", 0))
                        slot = tool_calls_map.setdefault(idx, {"id": "", "name": "", "arguments": ""})
                        if tc.get("id"):
                            slot["id"] = str(tc["id"])
                        fn = tc.get("function") or {}
                        if fn.get("name"):
                            slot["name"] += str(fn["name"])
                        if fn.get("arguments"):
                            slot["arguments"] += str(fn["arguments"])
                if choices[0].get("finish_reason"):
                    finish_reason = choices[0]["finish_reason"]

    t_end = time.monotonic()
    total_s = max(t_end - t0, 1e-6)
    ttft_s = max((first_tok_t - t0) if first_tok_t is not None else total_s, 1e-6)
    decode_s = max(t_end - (first_tok_t or t0), 1e-6)
    prompt_toks = int(usage.get("prompt_tokens") or 0)
    cached_toks = int(((usage.get("prompt_tokens_details") or {}).get("cached_tokens")) or 0)
    comp_toks = int(usage.get("completion_tokens") or chunks)
    content = "".join(content_parts)
    reasoning = "".join(reasoning_parts)
    if "<think>" in content and "</think>" in content:
        m = re.search(r"<think>(.*?)</think>(.*)", content, flags=re.DOTALL)
        if m:
            reasoning += m.group(1)
            content = m.group(2).strip()

    tool_calls = [
        {
            "id": slot["id"] or f"call_{idx}",
            "type": "function",
            "function": {"name": slot["name"], "arguments": slot["arguments"]},
        }
        for idx, slot in sorted(tool_calls_map.items())
        if slot["name"]
    ]
    return {
        "prompt_tokens": prompt_toks,
        "cached_tokens": cached_toks,
        "completion_tokens": comp_toks,
        "ttft_s": round(ttft_s, 3),
        "decode_s": round(decode_s, 3),
        "total_s": round(total_s, 3),
        "prefill_tps": round(prompt_toks / ttft_s, 1) if prompt_toks else 0.0,
        "decode_tps": round(comp_toks / decode_s, 1) if comp_toks else 0.0,
        "finish_reason": finish_reason,
        "content": content,
        "reasoning": reasoning,
        "tool_calls": tool_calls,
    }


def run_agent_task(
    task: dict[str, Any],
    *,
    base_url: str,
    model: str,
    effort: str,
    max_tokens: int,
    temperature: float,
    top_p: float | None,
    top_k: int | None,
    presence_penalty: float | None,
    api_key: str | None,
    max_turns: int = 12,
) -> dict[str, Any]:
    with tempfile.TemporaryDirectory(prefix=f"bench-{task['id']}-") as tmp:
        workdir = Path(tmp)
        for rel, body in task["files"].items():
            p = workdir / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(body, encoding="utf-8")

        nonce = f"[session-{uuid.uuid4().hex[:8]}]\n"
        messages: list[dict[str, Any]] = [
            {
                "role": "system",
                "content": (
                    "You are an autonomous coding agent. Use the provided read, edit, and bash tools "
                    "to inspect files, make minimal targeted edits, and verify tests pass before giving your final answer."
                ),
            },
            {"role": "user", "content": nonce + task["prompt"]},
        ]
        turns = 0
        tool_calls_total = 0
        tool_errors = 0
        total_pt = 0
        total_cached = 0
        total_ct = 0
        total_ds = 0.0
        total_wall = 0.0
        first_ttft = 0.0
        last_finish = None

        for turn in range(1, max_turns + 1):
            turns = turn
            res = stream_chat(
                base_url,
                model,
                messages,
                max_tokens=max_tokens,
                reasoning_effort=effort,
                temperature=temperature,
                top_p=top_p,
                top_k=top_k,
                presence_penalty=presence_penalty,
                tools=PI_TOOLS,
                api_key=api_key,
            )
            if turn == 1:
                first_ttft = res["ttft_s"]
            total_pt += res["prompt_tokens"]
            total_cached += res["cached_tokens"]
            total_ct += res["completion_tokens"]
            total_ds += res["decode_s"]
            total_wall += res["total_s"]
            last_finish = res["finish_reason"]

            asst_msg: dict[str, Any] = {"role": "assistant", "content": res["content"] or ""}
            if res["reasoning"]:
                asst_msg["reasoning_content"] = res["reasoning"]
            if res["tool_calls"]:
                asst_msg["tool_calls"] = res["tool_calls"]
            messages.append(asst_msg)

            if not res["tool_calls"]:
                break

            for tc in res["tool_calls"]:
                tool_calls_total += 1
                fn_name = tc["function"]["name"]
                raw_args = tc["function"]["arguments"]
                try:
                    parsed = json.loads(raw_args) if raw_args else {}
                    if not isinstance(parsed, dict):
                        raise ValueError("arguments must be JSON object")
                except Exception as exc:
                    tool_errors += 1
                    tool_out = f"ERROR: malformed tool JSON: {exc}\n"
                else:
                    tool_out, ok_tool = _run_tool(workdir, fn_name, parsed)
                    if not ok_tool:
                        tool_errors += 1
                messages.append({
                    "role": "tool",
                    "tool_call_id": tc["id"],
                    "name": fn_name,
                    "content": tool_out,
                })

        ok, msg = grade_agent_workspace(workdir, task)
        return {
            "task": task["id"],
            "axis": "agent",
            "passed": ok,
            "grade_msg": msg,
            "turns": turns,
            "tool_calls": tool_calls_total,
            "tool_errors": tool_errors,
            "prompt_tokens": total_pt,
            "cached_tokens": total_cached,
            "completion_tokens": total_ct,
            "ttft_s": first_ttft,
            "prefill_tps": 0.0,
            "decode_tps": round(total_ct / max(total_ds, 1e-6), 1),
            "decode_s": round(total_ds, 3),
            "total_s": round(total_wall, 3),
            "finish_reason": last_finish,
        }


def run_self_test() -> int:
    print(f"=== Self-testing {len(SINGLE_TURN_TASKS)} single-turn + {len(AGENT_TASKS)} agentic tasks ===")
    for t in SINGLE_TURN_TASKS:
        ok_empty, _ = grade_single_turn("", t["tests"], t["kind"])
        if ok_empty:
            print(f"FAIL: {t['id']} passed empty code!")
            return 1
        ok_ref, msg = grade_single_turn(t["reference"], t["tests"], t["kind"])
        if not ok_ref:
            print(f"FAIL: {t['id']} reference failed: {msg}")
            return 1
        print(f"  [OK] single-turn {t['id']} ({t['kind']})")

    for t in AGENT_TASKS:
        with tempfile.TemporaryDirectory() as tmp:
            w = Path(tmp)
            for rel, body in t["files"].items():
                p = w / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            ok_start, _ = grade_agent_workspace(w, t)
            if ok_start:
                print(f"FAIL: {t['id']} passed unfixed starter workspace!")
                return 1
            for rel, old_s, new_s in t["reference_edits"]:
                out, edited = _run_tool(w, "edit", {"path": rel, "old_text": old_s, "new_text": new_s})
                if not edited:
                    print(f"FAIL: {t['id']} reference edit failed: {out}")
                    return 1
            ok_ref, msg = grade_agent_workspace(w, t)
            if not ok_ref:
                print(f"FAIL: {t['id']} reference failed: {msg}")
                return 1
            print(f"  [OK] agentic    {t['id']}")
    print("ALL 14 TASKS SELF-TESTED GREEN!")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--label", default="bench")
    ap.add_argument("--base-url", default="http://127.0.0.1:8198")
    ap.add_argument("--model", default="")
    ap.add_argument("--effort", default="xhigh")
    ap.add_argument("--max-tokens", type=int, default=65536)
    ap.add_argument("--temperature", type=float, default=1.0)
    ap.add_argument("--top-p", type=float, default=0.95)
    ap.add_argument("--top-k", type=int, default=20)
    ap.add_argument("--presence-penalty", type=float, default=0.0)
    ap.add_argument("--api-key", default=None)
    ap.add_argument("--suite", choices=("all", "single", "agent", "new"), default="all")
    ap.add_argument("--tasks", nargs="*", default=None)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    if args.self_test:
        return run_self_test()

    if not args.model:
        ap.error("--model is required unless --self-test")

    # Warmup
    stream_chat(
        args.base_url, args.model, [{"role": "user", "content": "Reply OK."}],
        max_tokens=16, reasoning_effort="none", temperature=0.0, api_key=args.api_key,
    )

    new_ids = {"sql_window_cte_bugfix", "ts_stream_framing", "pkg_semver_solver", "concurrency_mvcc_kv"}
    sel_single = []
    sel_agent = []
    if args.suite in ("all", "single"):
        sel_single = list(SINGLE_TURN_TASKS)
    elif args.suite == "new":
        sel_single = [t for t in SINGLE_TURN_TASKS if t["id"] in new_ids]
    if args.suite in ("all", "agent", "new"):
        sel_agent = list(AGENT_TASKS)
    if args.tasks:
        wanted = set(args.tasks)
        sel_single = [t for t in SINGLE_TURN_TASKS if t["id"] in wanted]
        sel_agent = [t for t in AGENT_TASKS if t["id"] in wanted]

    results: list[dict[str, Any]] = []
    for t in sel_single:
        nonce = f"# bench-nonce: {uuid.uuid4().hex[:8]}\n"
        res = stream_chat(
            args.base_url,
            args.model,
            [{"role": "user", "content": nonce + t["prompt"]}],
            max_tokens=args.max_tokens,
            reasoning_effort=args.effort,
            temperature=args.temperature,
            top_p=args.top_p,
            top_k=args.top_k,
            presence_penalty=args.presence_penalty,
            api_key=args.api_key,
        )
        code = extract_code(res["content"], t["kind"])
        ok, msg = grade_single_turn(code, t["tests"], t["kind"])
        row = {
            "task": t["id"],
            "axis": "single",
            "passed": ok,
            "grade_msg": msg,
            "prompt_tokens": res["prompt_tokens"],
            "cached_tokens": res["cached_tokens"],
            "completion_tokens": res["completion_tokens"],
            "ttft_s": res["ttft_s"],
            "prefill_tps": res["prefill_tps"],
            "decode_tps": res["decode_tps"],
            "decode_s": res["decode_s"],
            "total_s": res["total_s"],
            "finish_reason": res["finish_reason"],
        }
        results.append(row)
        status = "PASS" if ok else f"FAIL ({msg[:90]})"
        print(
            f"  [{args.label}] {t['id']:28s} {status:28s} "
            f"pt={row['prompt_tokens']:5d} ct={row['completion_tokens']:5d} "
            f"ttft={row['ttft_s']:5.2f}s decode={row['decode_tps']:6.1f} tok/s wall={row['total_s']:6.1f}s ({row['finish_reason']})",
            flush=True,
        )

    for t in sel_agent:
        row = run_agent_task(
            t,
            base_url=args.base_url,
            model=args.model,
            effort=args.effort,
            max_tokens=args.max_tokens,
            temperature=args.temperature,
            top_p=args.top_p,
            top_k=args.top_k,
            presence_penalty=args.presence_penalty,
            api_key=args.api_key,
        )
        results.append(row)
        status = "PASS" if row["passed"] else f"FAIL ({row['grade_msg'][:90]})"
        print(
            f"  [{args.label}] {t['id']:28s} {status:28s} "
            f"turns={row['turns']:2d} tools={row['tool_calls']:2d}(err={row['tool_errors']}) "
            f"ct={row['completion_tokens']:5d} decode={row['decode_tps']:6.1f} tok/s wall={row['total_s']:6.1f}s",
            flush=True,
        )

    single_rows = [r for r in results if r["axis"] == "single"]
    agent_rows = [r for r in results if r["axis"] == "agent"]
    total_ct = sum(r["completion_tokens"] for r in results)
    total_ds = sum(r["decode_s"] for r in results)
    total_wall = sum(r["total_s"] for r in results)
    long_row = next((r for r in results if r["task"] == "longctx_ledger_reconcile"), None)
    summary = {
        "label": args.label,
        "model": args.model,
        "effort": args.effort,
        "passed": sum(1 for r in results if r["passed"]),
        "total_tasks": len(results),
        "single_passed": sum(1 for r in single_rows if r["passed"]),
        "single_total": len(single_rows),
        "agent_passed": sum(1 for r in agent_rows if r["passed"]),
        "agent_total": len(agent_rows),
        "weighted_decode_tps": round(total_ct / max(total_ds, 1e-6), 1),
        "median_decode_tps": round(statistics.median(r["decode_tps"] for r in results), 1) if results else 0.0,
        "peak_decode_tps": round(max((r["decode_tps"] for r in results), default=0.0), 1),
        "longctx_prefill_tps": long_row["prefill_tps"] if long_row else 0.0,
        "total_completion_tokens": total_ct,
        "total_wall_s": round(total_wall, 1),
        "tasks": results,
    }
    print(
        f"==> {args.label} SUMMARY: {summary['passed']}/{summary['total_tasks']} PASS "
        f"(single {summary['single_passed']}/{summary['single_total']}, agent {summary['agent_passed']}/{summary['agent_total']}) | "
        f"decode={summary['weighted_decode_tps']} tok/s (med {summary['median_decode_tps']}, peak {summary['peak_decode_tps']}) | "
        f"tokens={total_ct} wall={summary['total_wall_s']}s\n",
        flush=True,
    )
    if args.out:
        Path(args.out).write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
