import assert from "node:assert/strict";
import { test } from "node:test";
import { NdjsonParser } from "../src/index.ts";

test("decodes a complete ASCII record", () => {
  const parser = new NdjsonParser();
  assert.deepEqual(parser.push(new TextEncoder().encode('{"id":1}\n')), [{ id: 1 }]);
});
