"""Load and select the pinned LiveCodeBench Lite test6 window."""

from __future__ import annotations

import base64
import hashlib
import io
import json
import pickle
import shutil
import tempfile
import urllib.request
import zlib
from pathlib import Path

REVISION = "0fe84c3912ea0c4d4a78037083943e8f0c4dd505"
DATASET = "livecodebench/code_generation_lite"
FILENAME = "test6.jsonl"
FILE_SHA256 = "bb4c364f71921c4495a6ad15abe1a927350b720009f4933e2e71f8af0f6fd1f5"
CACHE_DIR = Path(__file__).parent / ".cache"
SELECTION_PATH = Path(__file__).with_name("selected_12.json")
COUNTS = {"easy": 4, "medium": 6, "hard": 2}


def _verify(path: Path) -> None:
    with path.open("rb") as source:
        actual = hashlib.file_digest(source, "sha256").hexdigest()
    if actual != FILE_SHA256:
        raise ValueError(f"{path}: expected SHA-256 {FILE_SHA256}, got {actual}")


def dataset_path(cache_dir: Path = CACHE_DIR) -> Path:
    path = cache_dir / FILENAME
    if not path.exists():
        cache_dir.mkdir(parents=True, exist_ok=True)
        url = f"https://huggingface.co/datasets/{DATASET}/resolve/{REVISION}/{FILENAME}"
        with tempfile.NamedTemporaryFile(dir=cache_dir, delete=False) as target:
            pending = Path(target.name)
            try:
                with urllib.request.urlopen(url, timeout=60) as source:
                    shutil.copyfileobj(source, target)
                target.flush()
                _verify(pending)
                pending.replace(path)
            finally:
                pending.unlink(missing_ok=True)
    else:
        _verify(path)
    return path


def select_problems(path: Path) -> list[dict]:
    def rank(row: dict) -> str:
        identifier = f"codex-mlx-v1:{row['platform']}:{row['question_id']}"
        return hashlib.sha256(identifier.encode()).hexdigest()

    with path.open(encoding="utf-8") as source:
        rows = [json.loads(line) for line in source if line.strip()]
    selected = []
    for difficulty, count in COUNTS.items():
        stratum = sorted((row for row in rows if row["difficulty"] == difficulty), key=rank)
        if len(stratum) < count:
            raise ValueError(f"Expected at least {count} {difficulty} problems")
        selected.extend(stratum[:count])
    if {bool(row["starter_code"]) for row in selected} != {False, True}:
        raise ValueError("Selection must include stdin and functional problems")
    return selected


def selection_records(rows: list[dict]) -> list[dict]:
    return [
        {
            "question_id": row["question_id"],
            "platform": row["platform"],
            "title": row["question_title"],
            "difficulty": row["difficulty"],
        }
        for row in rows
    ]


def load_selection(cache_dir: Path = CACHE_DIR) -> list[dict]:
    rows = select_problems(dataset_path(cache_dir))
    if selection_records(rows) != json.loads(SELECTION_PATH.read_text(encoding="utf-8")):
        raise ValueError("Pinned dataset selection differs from selected_12.json")
    return rows


class _StringUnpickler(pickle.Unpickler):
    """The upstream pickle is a JSON string and needs no class resolution."""

    def find_class(self, module: str, name: str):
        raise pickle.UnpicklingError(f"Unexpected global in test data: {module}.{name}")

    def persistent_load(self, pid):
        raise pickle.UnpicklingError("Unexpected persistent object in test data")


def decode_private_tests(value: str) -> list[dict]:
    try:
        cases = json.loads(value)
    except json.JSONDecodeError:
        payload = zlib.decompress(base64.b64decode(value, validate=True))
        decoded = _StringUnpickler(io.BytesIO(payload)).load()
        if not isinstance(decoded, str):
            raise ValueError("Expected a pickled JSON string")
        cases = json.loads(decoded)
    if not isinstance(cases, list):
        raise ValueError("Expected a list of private test cases")
    return cases
