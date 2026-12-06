"""Process entry point for one LiveCodeBench test case."""

import contextlib
import json
import math
import random
import resource
import sys
from pathlib import Path

# LiveCodeBench provides common Python library imports, including List in starters.
STANDARD_MODULES = (
    "string re datetime collections heapq bisect copy math random statistics "
    "itertools functools operator io sys json builtins typing"
).split()


def main() -> None:
    source, mode, func_name, memory, cpu = sys.argv[1:]
    if sys.platform != "darwin":
        resource.setrlimit(resource.RLIMIT_AS, (int(memory), int(memory)))
    resource.setrlimit(resource.RLIMIT_CPU, (math.ceil(float(cpu)), math.ceil(float(cpu)) + 1))
    resource.setrlimit(resource.RLIMIT_FSIZE, (16 << 20, 16 << 20))
    resource.setrlimit(resource.RLIMIT_NOFILE, (64, 64))
    sys.setrecursionlimit(50_000)
    random.seed(0)

    namespace = {"__name__": "__main__" if mode == "stdin" else "solution", "__file__": source}
    for module in STANDARD_MODULES:
        exec(f"from {module} import *", namespace)
    for module in STANDARD_MODULES[:-2]:
        exec(f"import {module}", namespace)
    program = compile(Path(source).read_bytes(), source, "exec")
    if mode == "stdin":
        exec(program, namespace)
        return

    arguments = [json.loads(line) for line in sys.stdin.read().split("\n")]
    with contextlib.redirect_stdout(sys.stderr):
        exec(program, namespace)
        owner = namespace["Solution"]() if "Solution" in namespace else None
        function = getattr(owner, func_name) if owner is not None else namespace[func_name]
        result = function(*arguments)
    # LiveCodeBench accepts a tuple in place of a top-level list.
    if isinstance(result, tuple):
        result = list(result)
    sys.stdout.write(repr(result))


if __name__ == "__main__":
    main()
