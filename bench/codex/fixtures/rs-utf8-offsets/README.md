# Source positions

`LineIndex` maps between byte offsets and zero-based `Position` values
for editor diagnostics. Columns count UTF-16 code units. `Span` converts
an end-exclusive byte range to a pair of positions.

Run the dependency-free crate tests with `cargo test --offline`.
