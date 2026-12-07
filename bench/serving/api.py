"""Small standard-library HTTP client for the pinned oMLX endpoints."""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
import json
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen

from alloy.cli import resolve_local_api_key


class APIError(RuntimeError):
    def __init__(self, path: str, message: str, status: int | None = None):
        self.status = status
        detail = f"HTTP {status}: {message}" if status is not None else message
        super().__init__(f"{path}: {detail}")


class Client:
    def __init__(self, base_url: str, timeout: float = 600, *, base_path: str | None = None):
        self.base_url = base_url.rstrip("/").removesuffix("/v1")
        self.timeout = timeout
        self.api_key = resolve_local_api_key(self.base_url, base_path=base_path)

    @contextmanager
    def open(self, path: str, payload: dict | None = None, *, method: str | None = None,
             stream: bool = False):
        headers = {"Accept": "text/event-stream" if stream else "application/json"}
        data = None
        if payload is not None:
            data = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"
        request = Request(self.base_url + path, data=data, headers=headers, method=method)
        try:
            with urlopen(request, timeout=self.timeout) as response:
                yield response
        except HTTPError as exc:
            with exc:
                detail = exc.read(2048).decode(errors="replace")
            raise APIError(path, detail, exc.code) from exc
        except (URLError, TimeoutError) as exc:
            raise APIError(path, str(exc)) from exc

    def json(self, path: str, payload: dict | None = None, *, method: str | None = None):
        with self.open(path, payload, method=method) as response:
            return json.load(response)

    def events(self, path: str, payload: dict) -> Iterator[tuple[str | None, dict | None]]:
        with self.open(path, payload, stream=True) as response:
            yield from parse_sse(response)

    def admin_model(self, model: str, action: str) -> str:
        return f"/admin/api/models/{quote(model, safe='')}/{action}"


def parse_sse(lines) -> Iterator[tuple[str | None, dict | None]]:
    """Read SSE records, ignoring comments and dispatching only at a blank line."""
    event = None
    data = []
    for raw in lines:
        line = raw.decode("utf-8").rstrip("\r\n")
        if not line:
            if data:
                value = "\n".join(data)
                yield event, None if value == "[DONE]" else json.loads(value)
            event, data = None, []
            continue
        field, _, value = line.partition(":")
        if field == "event":
            event = value.removeprefix(" ")
        elif field == "data":
            data.append(value.removeprefix(" "))
    if data:
        raise ValueError("SSE connection closed before the event delimiter")
