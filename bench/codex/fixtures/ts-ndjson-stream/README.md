# NDJSON stream decoder

Import `NdjsonParser` from `src/index.ts`, feed each byte chunk to `push`,
then call `flush` at EOF. Each call returns records newly available from that
stream. Malformed JSON raises a SyntaxError.

Run the dependency-free tests with `npm test` (Node 22.6 or newer).
