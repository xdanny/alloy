import argparse
import json
from dataclasses import asdict
from pathlib import Path

from .client import iter_items


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Export catalog items as JSON")
    parser.add_argument("pages", type=Path)
    parser.add_argument("--page-size", type=int, default=100)
    parser.add_argument("--limit", type=int)
    args = parser.parse_args(argv)
    if args.page_size < 1:
        parser.error("--page-size must be positive")
    if args.limit is not None and args.limit < 0:
        parser.error("--limit cannot be negative")
    pages = json.loads(args.pages.read_text(encoding="utf-8"))

    def fetch(cursor: str | None, page_size: int) -> dict:
        return pages[cursor or ""]

    items = iter_items(fetch, page_size=args.page_size)
    if args.limit:
        items = [item for index, item in enumerate(items) if index < args.limit]
    print(json.dumps([asdict(item) for item in items]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
