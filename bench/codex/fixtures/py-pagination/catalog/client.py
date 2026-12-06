from collections.abc import Callable, Iterator

from .models import Item, decode_page

FetchPage = Callable[[str | None, int], dict]


def iter_items(fetch_page: FetchPage, *, page_size: int = 100) -> Iterator[Item]:
    cursor = None
    while True:
        page = decode_page(fetch_page(cursor, page_size))
        if not page.items or not page.next_cursor:
            break
        yield from page.items
        cursor = page.next_cursor
