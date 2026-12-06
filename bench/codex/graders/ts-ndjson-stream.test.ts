import assert from "node:assert/strict";
import { test } from "node:test";
import { NdjsonParser } from "./src/index.ts";

const encoder = new TextEncoder();

for (const chunkSize of [1, 3]) {
  test(`handles UTF-8, CRLF and trailing records at ${chunkSize}-byte boundaries`, () => {
    const parser = new NdjsonParser();
    const records = [{ label: "🐙" }, { label: "漢字" }, { label: "é🙂" }];
    const input = encoder.encode(records.map((row) => JSON.stringify(row)).join("\r\n"));
    const actual: unknown[] = [];
    for (let offset = 0; offset < input.length; offset += chunkSize) {
      actual.push(...parser.push(input.subarray(offset, offset + chunkSize)));
    }
    assert.deepEqual(actual, records.slice(0, 2));
    assert.deepEqual(parser.flush(), records.slice(2));
    assert.deepEqual(parser.flush(), []);
  });
}

test("skips empty frames and releases complete frames before flush", () => {
  const parser = new NdjsonParser();
  assert.deepEqual(parser.push(encoder.encode('\r\n{"ready":true}\r')), []);
  assert.deepEqual(parser.push(encoder.encode('\n\r\nfalse\n')), [{ ready: true }, false]);
  assert.deepEqual(parser.flush(), []);
});

test("supports a single unterminated scalar", () => {
  const parser = new NdjsonParser();
  assert.deepEqual(parser.push(encoder.encode("null")), []);
  assert.deepEqual(parser.flush(), [null]);
});

test("malformed frames still report a syntax error", () => {
  const parser = new NdjsonParser();
  assert.throws(() => parser.push(encoder.encode("{bad}\n")), SyntaxError);
  const tail = new NdjsonParser();
  tail.push(encoder.encode("{bad}"));
  assert.throws(() => tail.flush(), SyntaxError);
});
