#!/usr/bin/env python3
"""Verify frozen starters fail the external graders and patched starters pass."""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIXTURES = ("py-pagination", "ts-ndjson-stream", "rs-utf8-offsets")
PASS_MARKERS = {
    "py-pagination": ("Ran 8 tests", "\nOK\n"),
    "ts-ndjson-stream": ("# pass 5", "# fail 0", "# skipped 0"),
    "rs-utf8-offsets": ("4 passed; 0 failed; 0 ignored",),
}
FAIL_MARKERS = {
    "py-pagination": "FAILED (failures=",
    "ts-ndjson-stream": "# fail 5",
    "rs-utf8-offsets": "test result: FAILED.",
}


@dataclass(frozen=True)
class FixtureGrade:
    returncode: int
    timeout: bool
    output: str
    verified: bool = False

    @property
    def passed(self) -> bool:
        return self.returncode == 0 and not self.timeout and self.verified


def process_env(home: Path) -> dict[str, str]:
    # The fixtures use the host-installed toolchains without inheriting session keys.
    py_bin = str(Path(sys.executable).resolve().parent)
    base_path = os.environ.get("PATH", os.defpath)
    return {
        "HOME": str(home),
        "PATH": f"{py_bin}:{base_path}" if py_bin not in base_path.split(":") else base_path,
        "LANG": "en_US.UTF-8",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "RUSTUP_HOME": os.environ.get("RUSTUP_HOME", str(Path.home() / ".rustup")),
        "CARGO_HOME": os.environ.get("CARGO_HOME", str(Path.home() / ".cargo")),
    }


def stop_group(process: subprocess.Popen) -> None:
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)


def _grader_command(fixture: str, root: Path) -> list[str]:
    if fixture == "py-pagination":
        script = root / "_external_grade.py"
        shutil.copyfile(HERE / "graders" / f"{fixture}.py", script)
        return [sys.executable, "-I", "-B", str(script)]
    if fixture == "ts-ndjson-stream":
        script = root / "_external_grade.test.ts"
        shutil.copyfile(HERE / "graders" / f"{fixture}.test.ts", script)
        return ["node", "--disable-warning=ExperimentalWarning", "--experimental-strip-types", "--test", "--test-reporter=tap", str(script)]
    if fixture == "rs-utf8-offsets":
        tests = root / "tests"
        tests.mkdir(exist_ok=True)
        shutil.copyfile(HERE / "graders" / f"{fixture}.rs", tests / "external_grade.rs")
        return ["cargo", "test", "--offline", "--test", "external_grade"]
    raise ValueError(f"Unknown fixture: {fixture}")


def grade_fixture(fixture: str, workspace: Path, timeout: float = 30) -> FixtureGrade:
    # Copy after agent exit. Keep generated caches and repository configuration out.
    ignore = shutil.ignore_patterns(
        ".git", ".codex", ".cargo", "target", "node_modules", "__pycache__", "_external_grade*",
    )
    with tempfile.TemporaryDirectory(prefix="mlx-codex-grade-") as directory:
        root = Path(directory).resolve()
        source = root / "project"
        shutil.copytree(workspace, source, symlinks=True, ignore=ignore)
        if any(path.is_symlink() for path in source.rglob("*")):
            return FixtureGrade(1, False, "Fixture contains a symbolic link")
        home = root / "home"
        home.mkdir()
        env = {
            **process_env(home),
            "TMPDIR": str(root),
            "CARGO_TARGET_DIR": str(root / "target"),
            "CARGO_NET_OFFLINE": "true",
        }
        command = _grader_command(fixture, source)
        if sys.platform == "darwin":
            profile = (
                '(version 1) (allow default) (deny network*) (deny file-write*) '
                f'(allow file-write* (subpath {json.dumps(str(root))}) (literal "/dev/null")) '
                f'(deny file-read* (subpath {json.dumps(str(HERE))}))'
            )
            command = ["/usr/bin/sandbox-exec", "-p", profile, *command]
        with tempfile.TemporaryFile() as logs:
            try:
                process = subprocess.Popen(
                    command, cwd=source, env=env, stdin=subprocess.DEVNULL,
                    stdout=logs, stderr=subprocess.STDOUT, start_new_session=True,
                )
            except OSError as exc:
                return FixtureGrade(127, False, str(exc))

            timed_out = False
            try:
                process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
            finally:
                stop_group(process)
                process.wait()
            logs.seek(0)
            output = logs.read(256 << 10).decode("utf-8", errors="replace")
        verified = all(marker in output for marker in PASS_MARKERS[fixture])
        return FixtureGrade(process.returncode, timed_out, output, verified)


def verify_fixture(fixture: str) -> tuple[FixtureGrade, FixtureGrade]:
    starter = grade_fixture(fixture, HERE / "fixtures" / fixture)
    if starter.returncode <= 0 or starter.timeout or FAIL_MARKERS[fixture] not in starter.output:
        raise AssertionError(f"{fixture}: starter did not fail its tests cleanly\n{starter.output}")
    with tempfile.TemporaryDirectory(prefix="mlx-codex-reference-") as directory:
        root = Path(directory).resolve() / fixture
        shutil.copytree(HERE / "fixtures" / fixture, root)
        subprocess.run(
            ["git", "apply", str(HERE / "reference" / f"{fixture}.patch")],
            cwd=root, env=process_env(root), capture_output=True, check=True,
        )
        patched = grade_fixture(fixture, root)
    if not patched.passed:
        raise AssertionError(f"{fixture}: reference did not pass its external tests\n{patched.output}")
    return starter, patched


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", choices=FIXTURES, nargs="*")
    for fixture in parser.parse_args().fixtures or FIXTURES:
        starter, patched = verify_fixture(fixture)
        print(f"{fixture}: starter failed ({starter.returncode}), reference passed ({patched.returncode})")


if __name__ == "__main__":
    main()
