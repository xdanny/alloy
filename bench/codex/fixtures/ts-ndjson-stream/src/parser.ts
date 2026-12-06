import { LineSplitter } from "./splitter.ts";

export class NdjsonParser {
  #decoder = new TextDecoder();
  #splitter = new LineSplitter();

  push(bytes: Uint8Array): unknown[] {
    return this.#records(this.#splitter.push(this.#decoder.decode(bytes)));
  }

  flush(): unknown[] {
    return this.#records(this.#splitter.flush());
  }

  #records(lines: string[]): unknown[] {
    return lines.filter((line) => line.length > 0).map((line) => JSON.parse(line));
  }
}
