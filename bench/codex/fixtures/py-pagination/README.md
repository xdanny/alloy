# Catalog export

The SDK reads pages from a service and the CLI exports catalog records to JSON.
For local runs, pass a JSON page map where the key "" is the first cursor and
each value is an object containing "items" and an optional "next_cursor".
An item has "id" and "name" fields.

Run the CLI with `python -m catalog.cli pages.json --page-size 2 --limit 3`.
Run the unit tests with `python -m unittest discover -s tests`.
