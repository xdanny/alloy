export class LineSplitter {
  #pending = "";

  push(text: string): string[] {
    const lines = (this.#pending + text).split("\n");
    this.#pending = lines.pop() ?? "";
    return lines;
  }

  flush(): string[] {
    this.#pending = "";
    return [];
  }
}
