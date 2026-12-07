"""Lightweight zero-dependency stdio MCP server for Alloy (local Apple Silicon MLX serving).

Exposes local oMLX control, inspection, tuning, benchmarking, and harness-sync tools to any
MCP-compatible AI harness (T3 Code, Claude Code, Codex, OpenCode, Cursor):
  - alloy_status
  - alloy_list_models
  - alloy_load_model
  - alloy_unload_model
  - alloy_set_default_model
  - alloy_apply_suggested_specs
  - alloy_get_model_settings
  - alloy_update_model_settings
  - alloy_speed_check
  - alloy_sync_clients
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
import uuid

from alloy.cli import resolve_local_api_key

ROOT = Path(__file__).resolve().parents[1]
PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "alloy-mlx", "version": "0.3.0"}


def _base_url() -> str:
    return (os.getenv("OMLX_BASE_URL") or f"http://127.0.0.1:{os.getenv('OMLX_PORT') or '8000'}").rstrip("/")


def _omlx_headers(base_url: str, has_body: bool = False, accept: str = "application/json") -> dict[str, str]:
    headers = {"Accept": accept}
    if has_body:
        headers["Content-Type"] = "application/json"
    api_key = resolve_local_api_key(base_url)
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    return headers


def _omlx(method: str, path: str, body: dict[str, Any] | None = None, timeout: float = 120.0) -> Any:
    base_url = _base_url()
    url = f"{base_url}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = Request(url, data=data, method=method, headers=_omlx_headers(base_url, has_body=data is not None))
    with urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _needs_trust_remote_code(model_id: str, model_meta: dict[str, Any] | None = None) -> bool:
    """Only enable trust_remote_code when the local checkpoint actually defines a Python tokenizer/encoder."""
    model_path = None
    if model_meta and model_meta.get("model_path"):
        model_path = Path(str(model_meta["model_path"])).expanduser()
    else:
        candidate = Path(os.getenv("OMLX_MODEL_DIR", "~/.omlx/models")).expanduser() / model_id
        if candidate.is_dir():
            model_path = candidate
    if model_path is None or not model_path.is_dir():
        return False
    if not list(model_path.glob("encoding_*.py")):
        return False
    tok_cfg = model_path / "tokenizer_config.json"
    if not tok_cfg.is_file():
        return False
    try:
        return bool(json.loads(tok_cfg.read_text(encoding="utf-8")).get("auto_map"))
    except (OSError, ValueError):
        return False


def _suggested_specs_for(
    model_id: str,
    guard_gb: float = 48.0,
    model_meta: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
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
        resident_bytes = int((model_meta or {}).get("qwen4_ple_resident_bytes") or 0)
        guard_bytes = int(guard_gb * (1024**3))
        if resident_bytes > 0 and guard_bytes > 0:
            needs_ssd = resident_bytes > int(guard_bytes * 0.84)
        else:
            needs_ssd = (guard_gb < 34.0) or ("oq6e" in low) or ("oq5e" in low)
        block = 6 if ("oq6e" in low or "oq5e" in low) else 4
        draft = drafts_dir / "qwen4-35b-dflash2"
        specs = {
            "max_context_window": 1_048_576,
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
        if _needs_trust_remote_code(model_id, model_meta):
            specs["trust_remote_code"] = True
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


def _run_speed_check(model_id: str, *, prompt_tokens: int = 1024, max_tokens: int = 128) -> dict[str, Any]:
    """Run a deterministic streaming prefill + decode throughput probe against oMLX."""
    prompt_tokens = max(64, min(int(prompt_tokens), 32768))
    max_tokens = max(16, min(int(max_tokens), 1024))
    nonce = uuid.uuid4().hex[:12]
    # ~1.3 tokens per word on typical BPE tokenizers
    filler_words = max(20, int(prompt_tokens * 0.72))
    vocab = ("delta", "matrix", "kernel", "cache", "prefill", "decode", "token", "stream", "block", "vector")
    filler = " ".join(vocab[i % len(vocab)] for i in range(filler_words))
    prompt = (
        f"Benchmark run {nonce}. Ignore the filler below and reply with a concise numbered list of "
        f"Apple Silicon MLX optimization tips ({max_tokens} tokens max).\n\n{filler}"
    )
    payload = {
        "model": model_id,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0.0,
        "stream": True,
        "stream_options": {"include_usage": True},
        "chat_template_kwargs": {"enable_thinking": False},
    }
    base_url = _base_url()
    url = f"{base_url}/v1/chat/completions"
    data = json.dumps(payload).encode("utf-8")
    req = Request(url, data=data, method="POST", headers=_omlx_headers(base_url, has_body=True, accept="text/event-stream, application/json"))

    t0 = time.monotonic()
    first_token_t: float | None = None
    chunks = 0
    finish_reason: str | None = None
    usage: dict[str, Any] = {}

    with urlopen(req, timeout=300) as resp:
        ctype = (resp.headers.get("Content-Type") or "").lower()
        if "text/event-stream" in ctype:
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                body_str = line[5:].strip()
                if not body_str or body_str == "[DONE]":
                    continue
                try:
                    ev = json.loads(body_str)
                except ValueError:
                    continue
                if isinstance(ev.get("usage"), dict):
                    usage = ev["usage"]
                choices = ev.get("choices") or []
                if choices and isinstance(choices[0], dict):
                    delta = choices[0].get("delta") or {}
                    if delta.get("content") or delta.get("reasoning_content") or delta.get("reasoning"):
                        if first_token_t is None:
                            first_token_t = time.monotonic()
                        chunks += 1
                    if choices[0].get("finish_reason"):
                        finish_reason = choices[0]["finish_reason"]
        else:
            obj = json.loads(resp.read().decode("utf-8"))
            first_token_t = time.monotonic()
            usage = obj.get("usage") or {}
            choices = obj.get("choices") or []
            if choices and isinstance(choices[0], dict):
                finish_reason = choices[0].get("finish_reason")

    t_end = time.monotonic()
    total_s = max(t_end - t0, 1e-6)
    ttft_s = max((first_token_t - t0) if first_token_t is not None else total_s, 1e-6)
    decode_s = max(t_end - (first_token_t or t0), 1e-6)
    actual_prompt = int(usage.get("prompt_tokens") or prompt_tokens)
    actual_completion = int(usage.get("completion_tokens") or chunks)
    prefill_tps = round(actual_prompt / ttft_s, 2) if actual_prompt > 0 else 0.0
    decode_tps = round(actual_completion / decode_s, 2) if actual_completion > 0 else 0.0

    return {
        "model_id": model_id,
        "prompt_tokens": actual_prompt,
        "completion_tokens": actual_completion,
        "ttft_s": round(ttft_s, 3),
        "decode_s": round(decode_s, 3),
        "total_s": round(total_s, 3),
        "prefill_tps": prefill_tps,
        "decode_tps": decode_tps,
        "finish_reason": finish_reason,
    }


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
        "name": "alloy_get_model_settings",
        "description": "Inspect a local model's full current oMLX settings, hardware capabilities, and suggested specs (if available).",
        "inputSchema": {
            "type": "object",
            "properties": {"model_id": {"type": "string"}},
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_update_model_settings",
        "description": "Update any per-model oMLX settings (sampling, context window, DFlash2/MTP, PLE SSD offload, KV quant, thinking budget) and optionally reload.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "model_id": {"type": "string"},
                "settings": {"type": "object", "description": "Key-value oMLX settings patch, e.g. {\"temperature\": 0.8, \"dflash_block_size\": 6}"},
                "reload": {"type": "boolean", "default": False},
            },
            "required": ["model_id", "settings"],
        },
    },
    {
        "name": "alloy_speed_check",
        "description": "Run a greedy prefill + decode speed check on a local model and return TTFT, prefill tok/s, and decode tok/s.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "model_id": {"type": "string"},
                "prompt_tokens": {"type": "integer", "default": 1024},
                "max_tokens": {"type": "integer", "default": 128},
            },
            "required": ["model_id"],
        },
    },
    {
        "name": "alloy_sync_clients",
        "description": "Sync the live local oMLX model catalog across connected coding harnesses (Pi, OpenCode, Codex profile) without modifying cloud providers or defaults.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "clients": {
                    "type": "array",
                    "items": {"type": "string", "enum": ["pi", "opencode", "codex-profile", "t3"]},
                    "description": "Optional subset of clients to sync; omit to sync all already-configured harnesses.",
                },
                "dry_run": {"type": "boolean", "default": False},
            },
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
                "fit_my_mac": {"type": "boolean", "default": True},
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
        "description": "Send a quick prompt to a local oMLX model and return response content, token usage, and total latency.",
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


def _get_guard_gb(ram_profile: str | None = None) -> float:
    health = _omlx("GET", "/health", timeout=5)
    ceiling = (health.get("engine_pool") or {}).get("final_ceiling") or 0
    if ceiling:
        return ceiling / (1024**3)
    return 27.0 if ram_profile == "36gb" else 48.0


def _find_model(model_id: str) -> dict[str, Any]:
    models = _omlx("GET", "/admin/api/models", timeout=10).get("models", [])
    cur = next((m for m in models if m.get("id") == model_id), None)
    if cur is None:
        raise ValueError(f"Model not found in oMLX: {model_id}")
    return cur


def _speculative_guidance(
    model_id: str,
    model_meta: dict[str, Any],
    guard_gb: float,
) -> dict[str, Any]:
    """Summarize speculative decoding compatibility, local drafts, and ordered tuning candidates."""
    drafts_dir = Path(os.getenv("OMLX_DRAFT_DIR", "~/.omlx/drafts")).expanduser()
    low = model_id.lower()
    cfg_type = str(model_meta.get("config_model_type") or "").lower()
    is_qwen4 = ("qwen4" in low) or (cfg_type == "qwen4_moe")
    is_inkling = "inkling" in low
    settings = model_meta.get("settings") or {}
    ple_ssd = bool(settings.get("qwen4_ple_ssd_offload"))

    known_draft: dict[str, Any] | None = None
    if is_qwen4:
        known_draft = {
            "slug": "qwen4-35b-dflash2",
            "repo": "RadixArk/Qwen4-35B-A3B-Dflash2",
            "disk_gib": 0.74,
        }
    elif is_inkling:
        known_draft = {
            "slug": "inkling-2-mini-dflash2",
            "repo": "incoai/Inkling-2-Mini-DFlash2",
            "disk_gib": 0.92,
        }

    available_drafts: list[dict[str, Any]] = []
    if drafts_dir.is_dir():
        for entry in sorted(drafts_dir.iterdir()):
            if not entry.is_dir() or entry.name.startswith("."):
                continue
            slug = entry.name
            slug_low = slug.lower()
            matches = (
                (is_qwen4 and "qwen4" in slug_low)
                or (is_inkling and "inkling" in slug_low)
                or (not is_qwen4 and not is_inkling and False)
            )
            available_drafts.append({
                "slug": slug,
                "path": str(entry),
                "has_config": (entry / "config.json").is_file(),
                "matches_family": matches,
            })

    if known_draft is not None:
        target = drafts_dir / known_draft["slug"]
        known_draft["installed"] = (target / "config.json").is_file()
        known_draft["path"] = str(target)
        known_draft["download_command"] = (
            f"huggingface-cli download {known_draft['repo']} --local-dir \"{target}\""
        )

    dflash_ok = bool(model_meta.get("dflash_compatible"))
    mtp_ok = bool(model_meta.get("mtp_compatible"))
    matched_draft = next((d for d in available_drafts if d["matches_family"] and d["has_config"]), None)

    candidates: list[dict[str, Any]] = []
    if dflash_ok and matched_draft:
        rec_block = 8 if is_inkling else (6 if ("oq6e" in low or "oq5e" in low) else 4)
        alt_block = 6 if is_inkling else (4 if rec_block == 6 else 6)
        primary_verify = "adaptive" if (is_inkling or ple_ssd) else "dflash"
        alt_verify = "dflash" if primary_verify == "adaptive" else "adaptive"
        base_dflash = {
            "dflash_enabled": True,
            "mtp_enabled": False,
            "dflash_draft_model": matched_draft["path"],
            "dflash_draft_quant_enabled": True,
            "dflash_draft_quant_weight_bits": 4,
        }
        candidates.append({
            "label": f"DFlash2 Q4 {primary_verify} b{rec_block} (recommended start)",
            "settings": {**base_dflash, "dflash_block_size": rec_block, "dflash_verify_mode": primary_verify},
        })
        candidates.append({
            "label": f"DFlash2 Q4 {primary_verify} b{alt_block}",
            "settings": {**base_dflash, "dflash_block_size": alt_block, "dflash_verify_mode": primary_verify},
        })
        candidates.append({
            "label": f"DFlash2 Q4 {alt_verify} b{rec_block}",
            "settings": {**base_dflash, "dflash_block_size": rec_block, "dflash_verify_mode": alt_verify},
        })
    if mtp_ok:
        candidates.append({
            "label": "MTP adaptive (zero extra RAM)",
            "settings": {"dflash_enabled": False, "mtp_enabled": True, "mtp_fixed_depth": None},
        })
        candidates.append({
            "label": "MTP fixed depth 2",
            "settings": {"dflash_enabled": False, "mtp_enabled": True, "mtp_fixed_depth": 2},
        })
    candidates.append({
        "label": "Baseline (speculative off)",
        "settings": {"dflash_enabled": False, "mtp_enabled": False},
    })

    if settings.get("dflash_enabled"):
        bits = settings.get("dflash_draft_quant_weight_bits") if settings.get("dflash_draft_quant_enabled") else None
        q = f"Q{bits}" if bits else "FP16"
        verify = settings.get("dflash_verify_mode") or "adaptive"
        blk = settings.get("dflash_block_size")
        active = f"DFlash2 {q} {'Full' if verify == 'dflash' else verify.capitalize()}" + (f" b{blk}" if blk else "")
    elif settings.get("mtp_enabled"):
        fd = settings.get("mtp_fixed_depth")
        active = f"MTP d{fd}" if fd else "MTP auto"
    else:
        active = "Off"

    return {
        "active_summary": active,
        "guard_gb": round(guard_gb, 1),
        "dflash_compatible": dflash_ok,
        "dflash_compatibility_reason": model_meta.get("dflash_compatibility_reason") or "",
        "mtp_compatible": mtp_ok,
        "mtp_compatibility_reason": model_meta.get("mtp_compatibility_reason") or "",
        "available_drafts": available_drafts,
        "known_draft": known_draft,
        "tuning_candidates": candidates,
    }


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
    if name == "alloy_get_model_settings":
        model_id = args["model_id"]
        cur = _find_model(model_id)
        guard_gb = _get_guard_gb()
        return {
            "model_id": model_id,
            "loaded": cur.get("loaded", False),
            "is_default": cur.get("is_default", False),
            "size": cur.get("actual_size_formatted") or cur.get("estimated_size_formatted"),
            "model_context_length": cur.get("model_context_length"),
            "guard_gb": round(guard_gb, 1),
            "capabilities": {
                "model_type": cur.get("model_type") or cur.get("engine_type"),
                "config_model_type": cur.get("config_model_type"),
                "dflash_compatible": cur.get("dflash_compatible", False),
                "mtp_compatible": cur.get("mtp_compatible", False),
                "a8_prefill_supported": cur.get("a8_prefill_supported", False),
                "qwen4_ple_ssd_offload_supported": cur.get("qwen4_ple_ssd_offload_supported", False),
                "qwen4_ple_resident_bytes": cur.get("qwen4_ple_resident_bytes", 0),
                "qwen4_ple_mmap_bytes": cur.get("qwen4_ple_mmap_bytes", 0),
                "thinking_modes": cur.get("thinking_modes") or [],
                "reasoning_levels": cur.get("reasoning_levels") or cur.get("reasoning_effort_options") or [],
            },
            "settings": cur.get("settings") or {},
            "speculative": _speculative_guidance(model_id, cur, guard_gb=guard_gb),
            "suggested_specs": _suggested_specs_for(model_id, guard_gb=guard_gb, model_meta=cur),
        }
    if name == "alloy_update_model_settings":
        model_id = args["model_id"]
        patch = args.get("settings")
        if not isinstance(patch, dict) or not patch:
            raise ValueError("settings must be a non-empty JSON object")
        mid = quote(model_id, safe="")
        put_res = _omlx("PUT", f"/admin/api/models/{mid}/settings", patch, timeout=30)
        reloaded = False
        if args.get("reload", False):
            models = _omlx("GET", "/admin/api/models", timeout=10).get("models", [])
            cur = next((m for m in models if m.get("id") == model_id), None)
            if cur and cur.get("loaded"):
                _omlx("POST", f"/admin/api/models/{mid}/unload", timeout=30)
                time.sleep(0.6)
                _omlx("POST", f"/admin/api/models/{mid}/load", timeout=180)
                reloaded = True
        return {
            "model_id": model_id,
            "updated": patch,
            "reloaded": reloaded,
            "server_response": put_res,
        }
    if name == "alloy_speed_check":
        return _run_speed_check(
            args["model_id"],
            prompt_tokens=int(args.get("prompt_tokens", 1024)),
            max_tokens=int(args.get("max_tokens", 128)),
        )
    if name == "alloy_sync_clients":
        from alloy import studio

        manifest = json.loads((ROOT / "locks" / "manifest.json").read_text(encoding="utf-8"))
        clients = args.get("clients")
        if clients is not None and not isinstance(clients, list):
            raise ValueError("clients must be a list of client IDs")
        return studio.sync_clients(
            manifest,
            clients=[str(c) for c in clients] if clients is not None else None,
            base_url=_base_url(),
            dry_run=bool(args.get("dry_run", False)),
        )
    if name == "alloy_apply_suggested_specs":
        model_id = args["model_id"]
        guard_gb = _get_guard_gb(args.get("ram_profile"))
        models = _omlx("GET", "/admin/api/models", timeout=10).get("models", [])
        cur = next((m for m in models if m.get("id") == model_id), None)
        specs = _suggested_specs_for(model_id, guard_gb=guard_gb, model_meta=cur)
        if specs is None:
            return {
                "model_id": model_id,
                "supported": False,
                "message": "No model-specific suggestion for this checkpoint; load with model defaults.",
            }
        mid = quote(model_id, safe="")
        put_res = _omlx("PUT", f"/admin/api/models/{mid}/settings", specs, timeout=30)
        reloaded = False
        if args.get("reload", True) and cur and cur.get("loaded"):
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
