"""Contract tests for the catalog SDK and CLI."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path.cwd()))

from catalog.client import iter_items


def page(ids: str, next_cursor: str | None = None) -> dict:
    return {"items": [{"id": item, "name": item.upper()} for item in ids], "next_cursor": next_cursor}


class PaginationTests(unittest.TestCase):
    def collect(self, pages, *, page_size=2):
        cursors = []

        def fetch(cursor, requested_size):
            self.assertEqual(requested_size, page_size)
            cursors.append(cursor)
            return pages[cursor]

        return [item.id for item in iter_items(fetch, page_size=page_size)], cursors

    def cli(self, pages, *options):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "pages.json"
            path.write_text(json.dumps(pages), encoding="utf-8")
            return subprocess.run(
                [sys.executable, "-B", "-m", "catalog.cli", str(path), *options],
                capture_output=True, text=True, timeout=5,
            )

    def test_exact_page_multiple_keeps_terminal_page(self):
        actual = self.collect({None: page("ab", "next"), "next": page("cd")})
        self.assertEqual(actual, (list("abcd"), [None, "next"]))

    def test_empty_page_can_have_a_nonempty_cursor(self):
        actual = self.collect({
            None: page("a", "empty"), "empty": page("", "next"), "next": page("b"),
        })
        self.assertEqual(actual, (list("ab"), [None, "empty", "next"]))

    def test_empty_cursor_terminates_after_current_items(self):
        self.assertEqual(self.collect({None: page("a", "")}), (["a"], [None]))

    def test_deduplication_across_pages_retains_first_value(self):
        first = page("ab", "second")
        second = page("bcd", "third")
        second["items"][0]["name"] = "changed"
        third = page("ada")
        pages = {None: first, "second": second, "third": third}
        items = list(iter_items(lambda cursor, _: pages[cursor]))
        self.assertEqual([(i.id, i.name) for i in items], [(i, i.upper()) for i in "abcd"])

    def test_small_limit_does_not_fetch_later_pages(self):
        result = self.cli({"": page("abc", "unavailable")}, "--page-size", "3", "--limit", "2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), page("ab")["items"])

    def test_limit_counts_unique_items_and_outputs_json(self):
        result = self.cli(
            {"": page("ab", "second"), "second": page("acd", "unavailable")},
            "--page-size", "3", "--limit", "3",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), page("abc")["items"])

    def test_zero_limit_avoids_fetch(self):
        result = self.cli({}, "--limit", "0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [])

    def test_negative_limit_is_usage_error(self):
        result = self.cli({}, "--limit", "-1")
        self.assertEqual(result.returncode, 2)
        self.assertIn("--limit cannot be negative", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
