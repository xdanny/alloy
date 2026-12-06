"""Grade generated Python in a new bounded process for each official case."""

from __future__ import annotations

import ast
import contextlib
import ctypes
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from pathlib import Path

from .dataset import decode_private_tests

WORKER = Path(__file__).with_name("case_worker.py").resolve()
FENCE = re.compile(r"(?m)^[ \t]*```([^\n`]*)\r?\n")
THINKING = re.compile(r"<think>.*?</think>", re.IGNORECASE | re.DOTALL)
CODE_START = re.compile(r"(?m)^\s*(?:from\s|import\s|def\s|class\s|if\s|for\s|while\s|try:|print\(|\w+\s*=|#|@)")
TIMEOUT_SIGNALS = {signal.SIGXCPU, signal.SIGALRM}
IS_MAC = sys.platform == "darwin"

if IS_MAC:
    _rusage = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pid_rusage
    _rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]


@dataclass(frozen=True)
class Grade:
    failure_category: str
    tests_passed: int
    tests_total: int
    tests_run: int

    @property
    def passed(self) -> bool:
        return self.failure_category == "passed"


def extract_code(output: str) -> str:
    output = THINKING.sub("", output).strip()
    if not output or output.lower().startswith("<think>"):
        return ""
    blocks = []
    offset = 0
    while opening := FENCE.search(output, offset):
        closing = FENCE.search(output + "\n", opening.end())
        language = opening.group(1).strip().lower()
        body = output[opening.end():closing.start() if closing else None].strip()
        if body and language in {"", "py", "python", "python3"}:
            blocks.append((bool(language), body))
        if not closing:
            break
        offset = closing.end()
    if blocks:
        return max(blocks, key=lambda block: (block[0], len(block[1])))[1]
    if FENCE.search(output):
        return ""
    try:
        compile(output, "<candidate>", "exec")
    except SyntaxError:
        return output if CODE_START.search(output) else ""
    return output


def test_cases(problem: dict) -> tuple[str | None, list[dict]]:
    func = json.loads(problem["metadata"]).get("func_name")
    cases = json.loads(problem["public_test_cases"]) + decode_private_tests(problem["private_test_cases"])
    expected = "functional" if func else "stdin"
    if not cases or any(case["testtype"] != expected for case in cases):
        raise ValueError(f"Invalid test type or empty suite for {problem['question_id']}")
    return func, cases


def _stdin_matches(actual: str, expected: str) -> bool:
    lhs = actual.strip().split("\n")
    rhs = expected.strip().split("\n")
    if len(lhs) != len(rhs):
        return False
    for actual_line, expected_line in zip(lhs, rhs):
        if actual_line.strip() == expected_line.strip():
            continue
        try:
            if [Decimal(x) for x in actual_line.split()] != [
                Decimal(x) for x in expected_line.split()
            ]:
                return False
        except InvalidOperation:
            return False
    return True


def _resident_bytes(pid: int) -> int:
    # Darwin rusage_info_v0 is a 16-byte UUID followed by ten uint64 fields.
    values = (ctypes.c_uint64 * 12)()
    return values[8] if _rusage(pid, 0, ctypes.byref(values)) == 0 else 0


def _wait(process: subprocess.Popen, timeout: float, memory: int) -> str:
    deadline = time.monotonic() + timeout
    stopped = None
    while True:
        pid, status, usage = os.wait4(process.pid, os.WNOHANG)
        if pid:
            break
        if time.monotonic() >= deadline:
            stopped = "timeout"
        elif IS_MAC and _resident_bytes(process.pid) > memory:
            stopped = "runtime_error"
        if stopped:
            with contextlib.suppress(ProcessLookupError):
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except PermissionError:
                    os.kill(process.pid, signal.SIGKILL)
            _, status, usage = os.wait4(process.pid, 0)
            break
        time.sleep(0.005)

    process.returncode = os.waitstatus_to_exitcode(status)
    # Reap remaining members of the group even if the Python process exited first.
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(process.pid, signal.SIGKILL)
    if stopped:
        return stopped
    peak = usage.ru_maxrss * (1 if IS_MAC else 1024)
    if peak > memory:
        return "runtime_error"
    if -process.returncode in TIMEOUT_SIGNALS:
        return "timeout"
    return "runtime_error" if process.returncode else "passed"


def _run_case(
    source: Path, case: dict, func: str | None, timeout: float, memory: int, cwd: Path,
) -> str:
    command = [
        sys.executable, "-P", "-s", "-B", str(source.parent / WORKER.name), str(source),
        case["testtype"], func or "", str(memory), str(timeout),
    ]
    if IS_MAC:
        # uv may put its project venv under the denied checkout. The worker only needs the standard library.
        command[0] = sys._base_executable
        # Keep model-generated code offline and prevent writes outside this case.
        profile = (
            '(version 1) (allow default) (deny network*) (deny process-fork) '
            '(deny file-write*) '
            f'(deny file-read* (subpath {json.dumps(str(WORKER.parents[2]))})) '
            '(allow file-write* '
            f'(subpath {json.dumps(str(cwd))}) (literal "/dev/null"))'
        )
        command = ["/usr/bin/sandbox-exec", "-p", profile, *command]
    with tempfile.TemporaryFile() as inputs, tempfile.TemporaryFile() as output:
        inputs.write(case["input"].encode("utf-8"))
        inputs.seek(0)
        process = subprocess.Popen(
            command, cwd=cwd, stdin=inputs, stdout=output, stderr=subprocess.DEVNULL,
            start_new_session=True,
            env={"PATH": os.defpath, "HOME": str(cwd), "TMPDIR": str(cwd), "PYTHONHASHSEED": "0"},
        )
        result = _wait(process, timeout, memory)
        if result != "passed":
            return result
        output.seek(0)
        try:
            actual = output.read().decode("utf-8")
            matches = (
                ast.literal_eval(actual) == json.loads(case["output"])
                if func else _stdin_matches(actual, case["output"])
            )
        except (ValueError, SyntaxError, RecursionError):
            matches = False
        return "passed" if matches else "wrong_answer"


def grade(
    problem: dict,
    code: str,
    *,
    case_timeout: float = 5,
    problem_timeout: float = 35,
    memory_mib: int = 384,
    truncated: bool = False,
) -> Grade:
    func, cases = test_cases(problem)
    if not code.strip():
        return Grade("truncated" if truncated else "no_code", 0, len(cases), 0)
    try:
        compile(code, "<candidate>", "exec")
    except (SyntaxError, ValueError):
        return Grade("truncated" if truncated else "syntax_error", 0, len(cases), 0)

    deadline = time.monotonic() + problem_timeout
    passed = attempted = 0
    failure = None
    with tempfile.TemporaryDirectory(prefix="mlx-lcb-") as directory:
        root = Path(directory).resolve()
        source = root / "solution.py"
        source.write_text(code, encoding="utf-8")
        (root / WORKER.name).write_bytes(WORKER.read_bytes())
        for index, case in enumerate(cases):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                failure = "timeout"
                break
            cwd = root / str(index)
            cwd.mkdir()
            result = _run_case(source, case, func, min(remaining, case_timeout), memory_mib << 20, cwd)
            attempted += 1
            if result == "passed":
                passed += 1
            else:
                failure = failure or result
    category = "truncated" if truncated and failure else failure or "passed"
    return Grade(category, passed, len(cases), attempted)
