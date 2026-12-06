import unittest

from catalog.models import Item, decode_page


class DecodePageTests(unittest.TestCase):
    def test_decodes_items_and_cursor(self):
        page = decode_page({"items": [{"id": "a", "name": "Apple"}], "next_cursor": "next"})
        self.assertEqual(page.items, (Item("a", "Apple"),))
        self.assertEqual(page.next_cursor, "next")
