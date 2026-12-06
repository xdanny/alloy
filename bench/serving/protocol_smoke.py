"""Exercise Codex-style tool calls over the streaming oMLX Responses API."""

from __future__ import annotations

import argparse
from collections import defaultdict
import json
from pathlib import Path
import re
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from bench.serving.api import APIError, Client

PATH = "src/greeting.py"
OLD = "return 'hello'"
NEW = "return 'hello, world'"
TOOL_MARKUP = re.compile(r"</?tool_call\b|<function\s*=", re.IGNORECASE)
TASK = (
    f"Change {PATH} so greet() returns the exact string hello, world. "
    "First call read_file with the exact path to see the file. Once the source arrives, "
    "call shell_command with an apply_patch heredoc that changes the return statement. "
    "After the patch result arrives, reply with a short confirmation."
)


def tool(name: str, description: str, argument: str) -> dict:
    return {
        "type": "function", "name": name, "description": description,
        "parameters": {
            "type": "object", "properties": {argument: {"type": "string"}},
            "required": [argument], "additionalProperties": False,
        },
    }


TOOLS = [
    tool("read_file", "Read the source text at a path in the workspace.", "path"),
    tool("shell_command", "Execute an apply_patch heredoc in the workspace.", "command"),
]


class ProtocolError(ValueError):
    pass


def require(condition, message: str) -> None:
    if not condition:
        raise ProtocolError(message)


def object_arguments(arguments: str) -> dict:
    try:
        parsed = json.loads(arguments)
    except (TypeError, ValueError) as exc:
        raise ProtocolError("Invalid streamed function argument JSON") from exc
    require(isinstance(parsed, dict), "Function arguments must be a JSON object")
    return parsed


def read_response(events, model: str) -> dict:
    """Cross-check the terminal snapshot against streamed items and argument deltas."""
    terminal = None
    response_id = None
    argument_deltas = defaultdict(list)
    reasoning_deltas = defaultdict(list)
    text_deltas = defaultdict(list)
    reasoning_done = {}
    done_arguments = {}
    added_items = {}
    done_items = {}
    for wire_event, payload in events:
        if payload is None:
            continue
        kind = payload.get("type") or wire_event
        if wire_event and payload.get("type"):
            require(wire_event == kind, f"SSE event name differs from payload: {wire_event}")
        require(terminal is None, f"Unexpected event after response.completed: {kind}")
        if kind in {"error", "response.failed", "response.incomplete"}:
            raise ProtocolError(f"{kind}: {payload.get('response', payload).get('error') or payload.get('response', {}).get('incomplete_details')}")
        if kind == "response.created":
            require(response_id is None, "Duplicate response.created")
            response_id = payload["response"]["id"]
        elif kind in {"response.output_item.added", "response.output_item.done"}:
            index = payload["output_index"]
            item = payload["item"]
            items = added_items if kind.endswith(".added") else done_items
            require(index not in items, f"Duplicate {kind} at index {index}")
            items[index] = item
        elif kind == "response.function_call_arguments.delta":
            argument_deltas[(payload["output_index"], payload["item_id"])].append(payload["delta"])
        elif kind == "response.function_call_arguments.done":
            key = (payload["output_index"], payload["item_id"])
            require(key not in done_arguments, "Duplicate function arguments.done")
            done_arguments[key] = object_arguments(payload["arguments"])
        elif kind == "response.reasoning_summary_text.delta":
            reasoning_deltas[payload["item_id"]].append(payload["delta"])
        elif kind == "response.reasoning_summary_text.done":
            item_id = payload["item_id"]
            require(item_id not in reasoning_done, "Duplicate reasoning summary completion")
            reasoning_done[item_id] = payload["text"]
        elif kind == "response.output_text.delta":
            text_deltas[payload["item_id"]].append(payload["delta"])
        elif kind == "response.completed":
            terminal = payload["response"]

    require(terminal and terminal.get("status") == "completed", "Missing completed response")
    require(response_id and terminal.get("id") == response_id, "Terminal response ID mismatch")
    require(terminal.get("model") == model, "Unexpected model in completed response")
    output = terminal.get("output", [])
    require(bool(output), "Terminal response has no output")
    require(set(done_items) == set(range(len(output))), "Completed stream item indices differ from terminal output")
    require(len({item["id"] for item in output}) == len(output), "Duplicate terminal output IDs")
    reasoning = [item for item in output if item["type"] == "reasoning"]
    require(len(reasoning) <= 1, "Duplicate reasoning items")
    for item in reasoning:
        if item["id"] in reasoning_deltas:
            streamed = "".join(reasoning_deltas[item["id"]])
            saved = "".join(part["text"] for part in item.get("summary", []))
            require(streamed == reasoning_done.get(item["id"]) == saved,
                    "Streamed reasoning differs from the terminal summary")
    require(set(reasoning_deltas) == set(reasoning_done) <= {item["id"] for item in reasoning},
            "Orphaned reasoning events")
    call_keys = set()
    for index, item in enumerate(output):
        done = done_items[index]
        require(done["id"] == item["id"] and done["type"] == item["type"],
                f"Completed item mismatch at index {index}")
        if item["type"] == "message":
            streamed = "".join(text_deltas.pop(item["id"], ()))
            require(not TOOL_MARKUP.search(streamed), "Raw tool-call markup in assistant output")
            require(streamed == output_text({"output": [item]}),
                    "Streamed assistant text differs from the terminal message")
        if item["type"] != "function_call":
            continue
        added = added_items.get(index, {})
        key = (index, item["id"])
        call_keys.add(key)
        require(item.get("status") == done.get("status") == "completed",
                "Function call item did not complete")
        require(bool(item.get("call_id")) and item["call_id"] == done.get("call_id") == added.get("call_id"),
                "Function call ID changed during streaming")
        require(item.get("name") == done.get("name") == added.get("name"), "Function name changed during streaming")
        require(bool(argument_deltas[key]), "Function call has no streamed argument deltas")
        arguments = object_arguments("".join(argument_deltas[key]))
        require(arguments == done_arguments.get(key) == object_arguments(item["arguments"])
                == object_arguments(done["arguments"]), "Streamed and terminal function arguments differ")
    require(set(argument_deltas) == set(done_arguments) == call_keys, "Orphaned function argument events")
    require(not text_deltas, "Orphaned assistant text events")
    return terminal


def output_text(response: dict) -> str:
    return "".join(
        part.get("text", "") for item in response["output"] if item["type"] == "message"
        for part in item.get("content", []) if part["type"] == "output_text"
    )


def one_call(response: dict, expected: str) -> tuple[dict, dict]:
    calls = [item for item in response["output"] if item["type"] == "function_call"]
    require(len(calls) == 1, f"Expected one {expected} function call, got {len(calls)}")
    call = calls[0]
    require(call["name"] == expected, f"Expected {expected}, got {call['name']}")
    return call, object_arguments(call["arguments"])


def verify_patch(arguments: dict) -> None:
    command = arguments.get("command", "")
    require(isinstance(command, str), "shell_command command must be a string")
    lines = command.splitlines()
    require(bool(lines) and bool(re.match(r"^apply_patch\s*<<", lines[0])),
            "Expected an apply_patch heredoc in the shell_command call")
    require(f"*** Update File: {PATH}" in lines and "*** Begin Patch" in lines and "*** End Patch" in lines,
            "Patch does not target the fixture file")
    removed = [line[1:].strip().replace('"', "'") for line in lines if line.startswith("-")]
    added = [line[1:].strip().replace('"', "'") for line in lines if line.startswith("+")]
    require(OLD in removed and NEW in added, "Patch does not replace the fixture return value")


def run_flow(client: Client, model: str, *, chained: bool) -> dict:
    history = [{"type": "message", "role": "user", "content": TASK}]
    previous = None
    turns = []
    calls = []

    for turn in range(3):
        request = {
            "model": model, "input": history, "stream": True, "store": chained,
            "tools": TOOLS, "tool_choice": "auto", "parallel_tool_calls": False,
            "temperature": 0, "seed": 0, "max_output_tokens": 2048,
        }
        if previous is not None and chained:
            request["previous_response_id"] = previous
        try:
            response = read_response(client.events("/v1/responses", request), model)
            require(response.get("previous_response_id") == request.get("previous_response_id"),
                    "Terminal previous_response_id does not match the request")
            previous = response["id"]
            text = output_text(response)
            require(not TOOL_MARKUP.search(text), "Raw tool-call markup in assistant output")
            turns.append({"response_id": previous, "usage": response.get("usage")})
            if turn == 2:
                require(text.strip(), "Missing final assistant answer")
                require(not any(item["type"] == "function_call" for item in response["output"]),
                        "Unexpected extra function call after patch result")
                return {"turns": turns, "call_ids": calls, "final_text": text}

            call, arguments = one_call(response, ("read_file", "shell_command")[turn])
            if turn == 0:
                require(arguments == {"path": PATH}, "read_file requested the wrong fixture path")
                result = f"def greet():\n    {OLD}\n"
            else:
                verify_patch(arguments)
                result = f"Exit code: 0\nSuccess. Updated {PATH}."
            require(call["call_id"] not in calls, "Call ID reused across tool round-trips")
            calls.append(call["call_id"])
            fixture_output = {"type": "function_call_output", "call_id": call["call_id"], "output": result}
            # These tool outputs are fixtures. The model's shell command is never executed.
            history = [fixture_output] if chained else [*history, *response["output"], fixture_output]
        except (APIError, ValueError, KeyError) as exc:
            mode = "previous_response_id" if chained else "full-history"
            raise ProtocolError(f"{mode}, turn {turn + 1}: {exc}") from exc


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default="http://127.0.0.1:8000")
    parser.add_argument("--model", required=True)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--timeout", type=float, default=600)
    args = parser.parse_args()
    client = Client(args.base_url, args.timeout)
    result = {"model": args.model, "flows": {}}
    for mode in ("full_history", "previous_response_id"):
        try:
            result["flows"][mode] = {"status": "passed", **run_flow(
                client, args.model, chained=mode == "previous_response_id",
            )}
        except ProtocolError as exc:
            result["flows"][mode] = {"status": "failed", "error": str(exc)}
    output = json.dumps(result, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(output)
    print(output, end="")
    if any(flow["status"] == "failed" for flow in result["flows"].values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
