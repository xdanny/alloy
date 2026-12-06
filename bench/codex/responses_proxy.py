"""Loopback transport that counts and bounds Codex model requests."""

from __future__ import annotations

import contextlib
import hashlib
import http.client
import json
import re
import socket
import threading
from collections import Counter
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

INVALID_ARGUMENTS = re.compile(
    r"failed to (?:parse|deserialize) (?:function|tool) arguments|invalid (?:function|tool) arguments",
    re.IGNORECASE,
)


@dataclass
class RequestTrace:
    request_hash: str
    model: str
    calls: dict[str, bool] = field(default_factory=dict)
    usage: dict | None = None
    malformed_response: bool = False

    def observe(self, event: dict) -> None:
        kind = event.get("type")
        if kind == "response.output_item.done":
            self._call(event.get("item") or {})
        response = event.get("response") if kind in {
            "response.completed", "response.incomplete", "response.failed",
        } else None
        if kind is None and event.get("object") == "response":
            response = event
        if response:
            for item in response.get("output") or ():
                self._call(item)
            self.usage = response.get("usage")
            error = response.get("error") or {}
            self.malformed_response = error.get("code") in {"invalid_tool_call", "incomplete_tool_call"}

    def _call(self, item: dict) -> None:
        kind = item.get("type")
        if kind not in {"function_call", "custom_tool_call", "shell_call", "local_shell_call", "apply_patch_call"}:
            return
        identifier = item.get("call_id") or item.get("id") or json.dumps(item, sort_keys=True)
        invalid = False
        if kind == "function_call":
            try:
                invalid = not item.get("name") or not isinstance(json.loads(item["arguments"]), dict)
            except (KeyError, TypeError, ValueError):
                invalid = True
        self.calls[identifier] = self.calls.get(identifier, False) or invalid


class ResponsesProxy:
    def __init__(self, base_url: str, api_key: str, model: str, max_turns: int, timeout: float):
        upstream = urlsplit(base_url.rstrip("/"))
        if upstream.scheme not in {"http", "https"} or not upstream.hostname:
            raise ValueError(f"Invalid model endpoint: {base_url}")
        self.upstream = upstream
        self.api_key = api_key
        self.model = model
        self.max_turns = max_turns
        self.timeout = timeout
        self.traces: list[RequestTrace] = []
        self.turn_limit = False
        self.rejected_calls: set[str] = set()
        self.errors: list[str] = []
        self.lock = threading.Lock()
        self.connections: set[http.client.HTTPConnection] = set()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), self._handler())
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server.server_port}"

    def __enter__(self) -> ResponsesProxy:
        self.thread.start()
        return self

    def __exit__(self, *_exc) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        with self.lock:
            for connection in self.connections:
                if connection.sock:
                    with contextlib.suppress(OSError):
                        connection.sock.shutdown(socket.SHUT_RDWR)

    def malformed_calls(self) -> set[str]:
        invalid = {call for trace in self.traces for call, bad in trace.calls.items() if bad}
        malformed_responses = {
            f"response:{index}" for index, trace in enumerate(self.traces) if trace.malformed_response
        }
        return invalid | self.rejected_calls | malformed_responses

    def usage(self) -> dict | None:
        # This covers completed provider responses when Codex has no turn usage.
        completed = [trace.usage for trace in self.traces if trace.usage is not None]
        if not completed:
            return None
        tot = Counter(input_tokens=0, cached_input_tokens=0, output_tokens=0)
        for usage in completed:
            tot.update({
                "input_tokens": usage.get("input_tokens") or 0,
                "cached_input_tokens": (usage.get("input_tokens_details") or {}).get("cached_tokens") or 0,
                "output_tokens": usage.get("output_tokens") or 0,
            })
        return dict(tot)

    def _handler(self):
        proxy = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _format, *_args):
                pass

            def _error(self, status: int, message: str) -> None:
                payload = json.dumps({"error": {"message": message}}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self):
                if urlsplit(self.path).path not in {"/health", "/v1/models", "/v1/models/status"}:
                    self._error(404, "Unsupported benchmark endpoint")
                    return
                self._forward(None, None)

            def do_POST(self):
                if urlsplit(self.path).path != "/v1/responses":
                    self._error(404, "Unsupported benchmark endpoint")
                    return
                try:
                    body = self.rfile.read(int(self.headers["Content-Length"]))
                    payload = json.loads(body)
                    model = payload["model"]
                    digest = hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
                except (KeyError, ValueError, TypeError):
                    self._error(400, "Invalid Responses API request")
                    return
                if model != proxy.model:
                    with proxy.lock:
                        proxy.errors.append(f"Requested model {model!r} differs from {proxy.model!r}")
                    self._error(400, "Codex selected an unexpected model")
                    return
                inputs = payload.get("input")
                with proxy.lock:
                    if isinstance(inputs, list):
                        for item in inputs:
                            if not isinstance(item, dict) or item.get("type") != "function_call_output":
                                continue
                            message = item.get("output")
                            if isinstance(message, str) and INVALID_ARGUMENTS.match(message):
                                proxy.rejected_calls.add(item.get("call_id") or message)
                    if len(proxy.traces) >= proxy.max_turns:
                        proxy.turn_limit = True
                        trace = None
                    else:
                        trace = RequestTrace(digest, model)
                        proxy.traces.append(trace)
                if trace is None:
                    self._error(400, f"Benchmark request limit reached ({proxy.max_turns})")
                    return
                self._forward(body, trace)

            def _forward(self, body: bytes | None, trace: RequestTrace | None):
                upstream = proxy.upstream
                base_path = upstream.path.removesuffix("/v1")
                client_type = http.client.HTTPSConnection if upstream.scheme == "https" else http.client.HTTPConnection
                client = client_type(upstream.hostname, upstream.port, timeout=proxy.timeout)
                with proxy.lock:
                    proxy.connections.add(client)
                headers = {
                    "Accept": self.headers.get("Accept", "application/json"),
                    "Content-Type": self.headers.get("Content-Type", "application/json"),
                }
                if proxy.api_key:
                    headers["Authorization"] = f"Bearer {proxy.api_key}"
                response_started = False
                try:
                    client.request(self.command, base_path + self.path, body, headers)
                    response = client.getresponse()
                    content_type = response.getheader("Content-Type", "application/json")
                    if response.status >= 400 and trace is not None:
                        with proxy.lock:
                            proxy.errors.append(f"Upstream HTTP {response.status}")
                    self.send_response(response.status)
                    self.send_header("Content-Type", content_type)
                    self.end_headers()
                    response_started = True
                    if "text/event-stream" in content_type:
                        for line in iter(response.readline, b""):
                            if trace is not None and line.startswith(b"data:"):
                                self._observe(trace, line[5:].strip())
                            self.wfile.write(line)
                            self.wfile.flush()
                    else:
                        content = response.read()
                        if trace is not None:
                            self._observe(trace, content)
                        self.wfile.write(content)
                except (BrokenPipeError, ConnectionResetError) as exc:
                    if not response_started:
                        with proxy.lock:
                            proxy.errors.append(str(exc))
                        with contextlib.suppress(OSError):
                            self._error(502, str(exc))
                except (OSError, http.client.HTTPException) as exc:
                    if trace is not None:
                        with proxy.lock:
                            proxy.errors.append(str(exc))
                    if not response_started:
                        with contextlib.suppress(OSError):
                            self._error(502, str(exc))
                finally:
                    client.close()
                    with proxy.lock:
                        proxy.connections.discard(client)

            @staticmethod
            def _observe(trace: RequestTrace, data: bytes) -> None:
                try:
                    event = json.loads(data)
                except (ValueError, UnicodeError):
                    return
                if isinstance(event, dict):
                    with proxy.lock:
                        trace.observe(event)

        return Handler
