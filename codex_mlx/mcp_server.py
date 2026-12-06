"""Lightweight zero-dependency stdio MCP server for Alloy (local Apple Silicon MLX serving).

Exposes local oMLX control tools to any MCP-compatible AI harness (T3 Code, Claude Code, Codex, OpenCode, Cursor):
  - alloy_status
  - alloy_list_models
  - alloy_load_model
  - alloy_unload_model
  - alloy_set_default_model
  - alloy_apply_suggested_specs
  - alloy_search_hf_models
  - alloy_download_hf_model
  - alloy_quick_test
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import time
from typing import Any
from urllib.parse import quote
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "alloy-mlx", "version": "0.2.0"}


def _base_url() -> str:
    return (os.getenv("OMLX_BASE_URL") or f"http://127.0.0.1:{os.getenv('OMLX_PORT') or '8000'}").rstrip("/")


def _omlx(method: str, path: str, body: dict[str, Any] | None = None, timeout: float = 120.0) -> Any:
    url = f"{_base_url()}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Accept": "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    api_key = os.getenv("OMLX_API_KEY")
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = Request(url, data=data, method=method, headers=headers)
    with urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _suggested_specs_for(model_id: str, guard_gb: float = 48.0) -> dict[str, Any] | None:
    """Return researched optimal oMLX settings for supported model families, or None if unrecognized."""
    drafts_dir = Path(os.getenv("OMLX_DRAFT_DIR", "~/.omlx/drafts")).expanduser()
    low = model_id.lower()

    if "inkling" in low:
        draft = drafts_dir / "inkling-2-mini-dflash2"
        specs: dict[str, Any] = {
            "max_context_window": 1_048_576,
            "mtp_enabled": False,
            "turboquant_kv_enabled": False,
            "temperature": 1.0,
            "thinking_budget_enabled": True,
            "thinking_budget_tokens": 2048,
        }
        if (draft / "config.json").is_file():
            specs.update({
                "dflash_enabled": True,
                "dflash_draft_model": str(draft),
                "dflash_draft_quant_enabled": True,
                "dflash_draft_quant_weight_bits": 4,
                "dflash_block_size": 8,
                "dflash_verify_mode": "adaptive",
            })
        return specs

    if "qwen3.5" in low or "qwen3_5" in low:
        return {
            "max_context_window": 262_144,
            "mtp_enabled": True,
            "dflash_enabled": False,
            "a8_prefill_enabled": True,
            "a8_prefill_min_tokens": 4096,
            "turboquant_kv_enabled": False,
            "temperature": 0.7,
            "top_p": 0.8,
            "top_k": 20,
            "min_p": 0.0,
            "presence_penalty": 1.5,
            "repetition_penalty": 1.0,
        }

    if "qwen4" in low:
        is_oq = "oq" in low
        needs_ssd = (guard_gb < 34.0) or ("oq6e" in low) or ("oq5e" in low)
        block = 6 if ("oq6e" in low or "oq5e" in low) else 4
        draft = drafts_dir / "qwen4-35b-dflash2"
        specs = {
            "max_context_window": 1_048_576,
            "trust_remote_code": is_oq,
            "qwen4_ple_ssd_offload": needs_ssd,
            "mtp_enabled": False,
            "a8_prefill_enabled": True,
            "a8_prefill_min_tokens": 4096,
            "turboquant_kv_enabled": False,
            "temperature": 1.0,
            "top_p": 0.95,
            "top_k": 20,
            "min_p": 0.0,
            "presence_penalty": 0.0,
            "repetition_penalty": 1.0,
            "preserve_thinking": True,
        }
        if (draft / "config.json").is_file():
            specs.update({
                "dflash_enabled": True,
                "dflash_draft_model": str(draft),
                "dflash_draft_quant_enabled": True,
                "dflash_draft_quant_weight_bits": 4,
                "dflash_block_size": block,
                "dflash_verify_mode": "adaptive" if needs_ssd else "dflash",
            })
        return specs

    return None


TOOLS: list[dict[str, Any]] = [
    {
        "name": "alloy_status",
        "description": "Get live oMLX server health, memory usage vs guard, loaded models, and throughput stats.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "alloy_list_models",
        "description": "List all local MLX models in oMLX with load state, size, context window, and speculative settings.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "alloy_load_model",
        "description": "Load a local MLX model into unified memory.",
        "inputSchema": {
            "type": "object",
            "properties": {"model_id": {"type": "string", "description": "Model ID, e.g. qwen4-35b-oq6e-mtp"}},
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_unload_model",
        "description": "Unload a loaded MLX model from unified memory.",
        "inputSchema": {
            "type": "object",
            "properties": {"model_id": {"type": "string"}},
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_set_default_model",
        "description": "Set the default local MLX model in oMLX.",
        "inputSchema": {
            "type": "object",
            "properties": {"model_id": {"type": "string"}},
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_apply_suggested_specs",
        "description": "Apply Alloy's researched optimal speed + quality settings (DFlash2 Q4, PLE residency, 1M context, official temp=1.0) to a model.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "model_id": {"type": "string"},
                "ram_profile": {"type": "string", "enum": ["64gb", "36gb"], "default": "64gb"},
                "reload": {"type": "boolean", "default": True},
            },
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_search_hf_models",
        "description": "Search Hugging Face for MLX models that can be downloaded and mounted directly into oMLX.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "limit": {"type": "integer", "default": 10},
                "mlx_only": {"type": "boolean", "default": True},
            },
            "required": ["query"],
        },
    },
    {
        "name": "alloy_download_hf_model",
        "description": "Start downloading and mounting a Hugging Face model repo directly into oMLX.",
        "inputSchema": {
            "type": "object",
            "properties": {"repo_id": {"type": "string", "description": "Hugging Face repo, e.g. mlx-community/Qwen4-35B-A3B-oQ5e-mtp"}},
            "required": ["repo_id"],
        },
    },
    {
        "name": "alloy_quick_test",
        "description": "Send a quick prompt to a local oMLX model and return response, TTFT, and decode tok/s.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "model_id": {"type": "string"},
                "prompt": {"type": "string"},
                "max_tokens": {"type": "integer", "default": 256},
                "thinking": {"type": "boolean", "default": False},
            },
            "required": ["model_id", "prompt"],
        },
    },
]


def _call_tool(name: str, args: dict[str, Any]) -> Any:
    if name == "alloy_status":
        return {
            "base_url": _base_url(),
            "health": _omlx("GET", "/health", timeout=5),
            "stats": _omlx("GET", "/admin/api/stats", timeout=10),
        }
    if name == "alloy_list_models":
        raw = _omlx("GET", "/admin/api/models", timeout=10)
        return [
            {
                "id": m["id"],
                "loaded": m.get("loaded", False),
                "is_default": m.get("is_default", False),
                "size": m.get("actual_size_formatted") or m.get("estimated_size_formatted"),
                "context_window": (m.get("settings") or {}).get("max_context_window") or m.get("model_context_length"),
                "dflash_enabled": (m.get("settings") or {}).get("dflash_enabled", False),
                "ple_ssd": (m.get("settings") or {}).get("qwen4_ple_ssd_offload", False),
            }
            for m in raw.get("models", [])
        ]
    if name == "alloy_load_model":
        mid = quote(args["model_id"], safe="")
        return _omlx("POST", f"/admin/api/models/{mid}/load", timeout=180)
    if name == "alloy_unload_model":
        mid = quote(args["model_id"], safe="")
        return _omlx("POST", f"/admin/api/models/{mid}/unload", timeout=30)
    if name == "alloy_set_default_model":
        mid = quote(args["model_id"], safe="")
        return _omlx("PUT", f"/admin/api/models/{mid}/settings", {"is_default": True}, timeout=15)
    if name == "alloy_apply_suggested_specs":
        model_id = args["model_id"]
        health = _omlx("GET", "/health", timeout=5)
        ceiling = (health.get("engine_pool") or {}).get("final_ceiling") or 0
        guard_gb = (ceiling / (1024**3)) if ceiling else (27.0 if args.get("ram_profile") == "36gb" else 48.0)
        specs = _suggested_specs_for(model_id, guard_gb=guard_gb)
        if specs is None:
            return {
                "model_id": model_id,
                "supported": False,
                "message": "No model-specific suggestion for this checkpoint; load with model defaults.",
            }
        mid = quote(model_id, safe="")
        put_res = _omlx("PUT", f"/admin/api/models/{mid}/settings", specs, timeout=30)
        reloaded = False
        if args.get("reload", True):
            models = _omlx("GET", "/admin/api/models", timeout=10).get("models", [])
            cur = next((m for m in models if m["id"] == model_id), None)
            if cur and cur.get("loaded"):
                _omlx("POST", f"/admin/api/models/{mid}/unload", timeout=30)
                time.sleep(0.6)
                _omlx("POST", f"/admin/api/models/{mid}/load", timeout=180)
                reloaded = True
        return {"model_id": model_id, "guard_gb": round(guard_gb, 1), "supported": True, "applied": specs, "reloaded": reloaded, "server_response": put_res}
    if name == "alloy_search_hf_models":
        q = quote(args["query"], safe="")
        limit = int(args.get("limit", 10))
        mlx_only = "true" if args.get("mlx_only", True) else "false"
        fit_my_mac = bool(args.get("fit_my_mac", True))
        res = _omlx("GET", f"/admin/api/hf/search?q={q}&sort=trending&limit={limit}&mlx_only={mlx_only}", timeout=25)
        if fit_my_mac and isinstance(res, dict) and isinstance(res.get("models"), list):
            try:
                status = _omlx("GET", "/v1/models/status", timeout=10)
                limit_bytes = int(status.get("final_ceiling") or 0)
            except Exception:
                limit_bytes = 0
            if limit_bytes > 0:
                filtered = []
                for item in res["models"]:
                    size = int(item.get("size") or item.get("size_bytes") or 0)
                    repo_low = str(item.get("repo_id") or item.get("id") or "").lower()
                    ple_capable = "qwen4" in repo_low or "qwen-4" in repo_low
                    est_ram = int(size * 0.62) if (ple_capable and size > limit_bytes * 0.78) else size
                    if size == 0 or est_ram <= limit_bytes:
                        filtered.append({**item, "estimated_ram_bytes": est_ram, "ple_ssd_offload": ple_capable and size > limit_bytes * 0.78})
                res = {**res, "models": filtered, "hardware_limit_bytes": limit_bytes}
        return res
    if name == "alloy_download_hf_model":
        return _omlx("POST", "/admin/api/hf/download", {"repo_id": args["repo_id"]}, timeout=30)
    if name == "alloy_quick_test":
        payload = {
            "model": args["model_id"],
            "messages": [{"role": "user", "content": args["prompt"]}],
            "max_tokens": int(args.get("max_tokens", 256)),
            "chat_template_kwargs": {"enable_thinking": bool(args.get("thinking", False))},
        }
        t0 = time.monotonic()
        res = _omlx("POST", "/v1/chat/completions", payload, timeout=180)
        elapsed = round(time.monotonic() - t0, 3)
        msg = (res.get("choices") or [{}])[0].get("message") or {}
        return {
            "model": args["model_id"],
            "elapsed_s": elapsed,
            "content": msg.get("content", ""),
            "reasoning": msg.get("reasoning_content") or msg.get("reasoning"),
            "usage": res.get("usage"),
        }
    raise ValueError(f"Unknown tool: {name}")


def _send(msg: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def run_mcp_stdio() -> None:
    """Serve JSON-RPC 2.0 MCP over stdio (newline-delimited JSON)."""
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        req_id = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            method = req.get("method", "")
            params = req.get("params") or {}

            if method == "initialize":
                _send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": PROTOCOL_VERSION,
                        "capabilities": {"tools": {}},
                        "serverInfo": SERVER_INFO,
                    },
                })
            elif method in ("notifications/initialized", "initialized"):
                continue
            elif method == "ping":
                _send({"jsonrpc": "2.0", "id": req_id, "result": {}})
            elif method == "tools/list":
                _send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}})
            elif method == "tools/call":
                tool_name = params.get("name", "")
                tool_args = params.get("arguments") or {}
                out = _call_tool(tool_name, tool_args)
                _send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": json.dumps(out, indent=2, ensure_ascii=False)}],
                        "isError": False,
                    },
                })
            elif req_id is not None:
                _send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Method not found: {method}"},
                })
        except Exception as exc:
            if req_id is not None:
                _send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": f"Error: {exc}"}],
                        "isError": True,
                    },
                })


if __name__ == "__main__":
    run_mcp_stdio()
