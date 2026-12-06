from dataclasses import dataclass


@dataclass(frozen=True)
class Item:
    id: str
    name: str


@dataclass(frozen=True)
class Page:
    items: tuple[Item, ...]
    next_cursor: str | None


def decode_page(payload: dict) -> Page:
    items = tuple(Item(id=row["id"], name=row["name"]) for row in payload["items"])
    return Page(items, payload.get("next_cursor"))
