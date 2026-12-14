"""Live oMLX model control: load, unload, settings, speculative guidance, speed checks, HF search, and quick tests."""

from __future__ import annotations

from collections.abc import Callable
import json
from pathlib import Path
import time
from typing import Any
from urllib.parse import quote
from urllib.request import Request, urlopen
import uuid

from alloy import omlx


def _headers(base_url: str, *, has_body: bool = False, accept: str = "application/json") -> dict[str, str]:
    headers = {"Accept": accept}
    if has_body:
        headers["Content-Type"] = "application/json"
    if api_key := omlx.resolve_api_key(base_url):
        headers["Authorization"] = f"Bearer {api_key}"
    return headers


def request_json(
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
    *,
    base_url: str | None = None,
    timeout: float = 120.0,
    opener: Callable[..., Any] | None = None,
) -> Any:
    root = (base_url or omlx.resolve_base_url()).rstrip("/").removesuffix("/v1")
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = Request(f"{root}{path}", data=data, method=method, headers=_headers(root, has_body=data is not None))
    with (opener or urlopen)(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _get_guard_gb(ram_profile: str | None = None, *, base_url: str | None = None) -> float:
    if ram_profile == "36gb":
        return 27.0
    if ram_profile == "64gb":
        return 48.0
    health = request_json("GET", "/health", base_url=base_url, timeout=5)
    ceiling = (health.get("engine_pool") or {}).get("final_ceiling") or 0
    return (ceiling / (1024**3)) if ceiling else 48.0


def _find_model(model_id: str, *, base_url: str | None = None) -> dict[str, Any]:
    models = request_json("GET", "/admin/api/models", base_url=base_url, timeout=10).get("models", [])
    cur = next((m for m in models if m.get("id") == model_id), None)
    if cur is None:
        raise ValueError(f"Model not found in oMLX: {model_id}")
    return cur


def _needs_trust_remote_code(model_id: str, model_meta: dict[str, Any] | None = None) -> bool:
    """Only enable trust_remote_code when the local checkpoint defines a Python tokenizer/encoder."""
    model_path: Path | None = None
    if model_meta and model_meta.get("model_path"):
        model_path = Path(str(model_meta["model_path"])).expanduser()
    else:
        for mdir in omlx.resolve_model_dirs():
            cand = mdir / model_id
            if cand.is_dir():
                model_path = cand
                break
    if model_path is None or not model_path.is_dir() or not list(model_path.glob("encoding_*.py")):
        return False
    tok_cfg = model_path / "tokenizer_config.json"
    if not tok_cfg.is_file():
        return False
    try:
        return bool(json.loads(tok_cfg.read_text(encoding="utf-8")).get("auto_map"))
    except (OSError, ValueError):
        return False


def suggested_specs_for(
    model_id: str,
    *,
    guard_gb: float = 48.0,
    model_meta: dict[str, Any] | None = None,
    drafts_dir: Path | None = None,
) -> dict[str, Any] | None:
    """Return researched optimal oMLX settings for supported model families, or None if unrecognized."""
    resolved_drafts = drafts_dir if drafts_dir is not None else omlx.resolve_drafts_dir()
    low = model_id.lower()

    if "inkling" in low:
        draft = resolved_drafts / "inkling-2-mini-dflash2"
        specs: dict[str, Any] = {
            "max_context_window": 1_048_576,
            "mtp_enabled": False,
            "turboquant_kv_enabled": False,
            "temperature": 1.0,
            "top_p": 1.0,
            "top_k": 0,
            "min_p": 0.0,
            "presence_penalty": 0.0,
            "repetition_penalty": 1.0,
            "thinking_budget_enabled": True,
            "thinking_budget_tokens": 6144,
        }
        if (draft / "config.json").is_file():
            specs.update({
                "dflash_enabled": True,
                "dflash_draft_model": str(draft),
                "dflash_draft_quant_enabled": True,
                "dflash_block_size": None,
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
        high_bit = any(tag in low for tag in ("oq8e", "mxfp8", "8bit", "oq6e", "oq5e", "6bit"))
        if resident_bytes > 0 and guard_bytes > 0:
            needs_ssd = resident_bytes > int(guard_bytes * 0.84)
        else:
            needs_ssd = (guard_gb < 34.0) or high_bit
        block = 6 if high_bit else 4
        draft = resolved_drafts / "qwen4-35b-dflash2"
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
            "thinking_budget_enabled": False,
        }
        if _needs_trust_remote_code(model_id, model_meta):
            specs["trust_remote_code"] = True
        if (draft / "config.json").is_file():
            specs.update({
                "dflash_enabled": True,
                "dflash_draft_model": str(draft),
                "dflash_draft_quant_enabled": True,
                "dflash_block_size": None,
                "dflash_verify_mode": "adaptive",
            })
        return specs

    return None


def speculative_guidance(
    model_id: str,
    model_meta: dict[str, Any],
    *,
    guard_gb: float,
    drafts_dir: Path | None = None,
) -> dict[str, Any]:
    """Summarize speculative decoding compatibility, local drafts, and ordered tuning candidates."""
    resolved_drafts = drafts_dir if drafts_dir is not None else omlx.resolve_drafts_dir()
    low = model_id.lower()
    cfg_type = str(model_meta.get("config_model_type") or "").lower()
    is_qwen4 = ("qwen4" in low) or (cfg_type == "qwen4_moe")
    is_inkling = "inkling" in low
    settings = model_meta.get("settings") or {}
    ple_ssd = bool(settings.get("qwen4_ple_ssd_offload"))

    known_draft: dict[str, Any] | None = None
    if is_qwen4:
        known_draft = {"slug": "qwen4-35b-dflash2", "repo": "incoai/Qwen4-35B-A3B-DFlash2", "disk_gib": 0.74}
    elif is_inkling:
        known_draft = {"slug": "inkling-2-mini-dflash2", "repo": "incoai/Inkling-2-Mini-DFlash2", "disk_gib": 0.92}

    available_drafts: list[dict[str, Any]] = []
    if resolved_drafts.is_dir():
        for entry in sorted(resolved_drafts.iterdir()):
            if not entry.is_dir() or entry.name.startswith("."):
                continue
            slug_low = entry.name.lower()
            matches = (is_qwen4 and "qwen4" in slug_low) or (is_inkling and "inkling" in slug_low)
            available_drafts.append({
                "slug": entry.name,
                "path": str(entry),
                "has_config": (entry / "config.json").is_file(),
                "matches_family": matches,
            })

    if known_draft is not None:
        target = resolved_drafts / known_draft["slug"]
        known_draft["installed"] = (target / "config.json").is_file()
        known_draft["path"] = str(target)

    dflash_ok = bool(model_meta.get("dflash_compatible"))
    mtp_ok = bool(model_meta.get("mtp_compatible"))
    matched_draft = next((d for d in available_drafts if d["matches_family"] and d["has_config"]), None)

    candidates: list[dict[str, Any]] = []
    if dflash_ok and matched_draft:
        high_bit = any(tag in low for tag in ("oq8e", "8bit", "ud-q8", "q8_0", "oq6e", "6bit", "ud-q6", "oq5e"))
        rec_block = 8 if is_inkling else (6 if high_bit else 4)
        alt_block = 6 if is_inkling else (4 if rec_block == 6 else 6)
        primary_verify = "adaptive" if (is_inkling or ple_ssd) else "dflash"
        alt_verify = "dflash" if primary_verify == "adaptive" else "adaptive"
        base_dflash = {
            "dflash_enabled": True,
            "mtp_enabled": False,
            "dflash_draft_model": matched_draft["path"],
            "dflash_draft_quant_enabled": True,
        }
        candidates.extend([
            {"label": "DFlash2 Q4 auto confidence-sized (recommended)", "settings": {**base_dflash, "dflash_block_size": None, "dflash_verify_mode": "adaptive"}},
            {"label": f"DFlash2 Q4 {primary_verify} b{rec_block}", "settings": {**base_dflash, "dflash_block_size": rec_block, "dflash_verify_mode": primary_verify}},
            {"label": f"DFlash2 Q4 {primary_verify} b{alt_block}", "settings": {**base_dflash, "dflash_block_size": alt_block, "dflash_verify_mode": primary_verify}},
            {"label": f"DFlash2 Q4 {alt_verify} b{rec_block}", "settings": {**base_dflash, "dflash_block_size": rec_block, "dflash_verify_mode": alt_verify}},
        ])
    if mtp_ok:
        candidates.extend([
            {"label": "MTP adaptive (zero extra RAM)", "settings": {"dflash_enabled": False, "mtp_enabled": True, "mtp_fixed_depth": None}},
            {"label": "MTP fixed depth 2", "settings": {"dflash_enabled": False, "mtp_enabled": True, "mtp_fixed_depth": 2}},
        ])
    candidates.append({"label": "Baseline (speculative off)", "settings": {"dflash_enabled": False, "mtp_enabled": False}})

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
        "mtp_compatible": mtp_ok,
        "available_drafts": available_drafts,
        "known_draft": known_draft,
        "tuning_candidates": candidates,
    }


def load_model(model_id: str, *, base_url: str | None = None) -> Any:
    return request_json("POST", f"/admin/api/models/{quote(model_id, safe='')}/load", base_url=base_url, timeout=180)


def unload_model(model_id: str, *, base_url: str | None = None) -> Any:
    return request_json("POST", f"/admin/api/models/{quote(model_id, safe='')}/unload", base_url=base_url, timeout=30)


def get_model_settings(model_id: str, *, base_url: str | None = None) -> dict[str, Any]:
    cur = _find_model(model_id, base_url=base_url)
    guard_gb = _get_guard_gb(base_url=base_url)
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
            "thinking_modes": cur.get("thinking_modes") or [],
            "reasoning_levels": cur.get("reasoning_levels") or cur.get("reasoning_effort_options") or [],
        },
        "settings": cur.get("settings") or {},
        "speculative": speculative_guidance(model_id, cur, guard_gb=guard_gb),
        "suggested_specs": suggested_specs_for(model_id, guard_gb=guard_gb, model_meta=cur),
    }


def update_model_settings(
    model_id: str,
    patch: dict[str, Any],
    *,
    reload: bool = False,
    base_url: str | None = None,
) -> dict[str, Any]:
    if not isinstance(patch, dict) or not patch:
        raise ValueError("settings must be a non-empty JSON object")
    mid = quote(model_id, safe="")
    put_res = request_json("PUT", f"/admin/api/models/{mid}/settings", patch, base_url=base_url, timeout=30)
    reloaded = False
    if reload:
        cur = next(
            (m for m in request_json("GET", "/admin/api/models", base_url=base_url, timeout=10).get("models", []) if m.get("id") == model_id),
            None,
        )
        if cur and cur.get("loaded"):
            unload_model(model_id, base_url=base_url)
            time.sleep(0.6)
            load_model(model_id, base_url=base_url)
            reloaded = True
    return {"model_id": model_id, "updated": patch, "reloaded": reloaded, "server_response": put_res}


def apply_suggested_specs(
    model_id: str,
    *,
    ram_profile: str | None = None,
    reload: bool = True,
    base_url: str | None = None,
) -> dict[str, Any]:
    guard_gb = _get_guard_gb(ram_profile, base_url=base_url)
    models = request_json("GET", "/admin/api/models", base_url=base_url, timeout=10).get("models", [])
    cur = next((m for m in models if m.get("id") == model_id), None)
    specs = suggested_specs_for(model_id, guard_gb=guard_gb, model_meta=cur)
    if specs is None:
        return {
            "model_id": model_id,
            "supported": False,
            "message": "No model-specific suggestion for this checkpoint; load with model defaults.",
        }
    res = update_model_settings(model_id, specs, reload=reload, base_url=base_url)
    return {
        "model_id": model_id,
        "guard_gb": round(guard_gb, 1),
        "supported": True,
        "applied": specs,
        "reloaded": res["reloaded"],
        "server_response": res["server_response"],
    }


def speed_check(
    model_id: str,
    *,
    prompt_tokens: int = 1024,
    max_tokens: int = 128,
    base_url: str | None = None,
) -> dict[str, Any]:
    """Run a deterministic streaming prefill + decode throughput probe against oMLX."""
    prompt_tokens = max(64, min(int(prompt_tokens), 32768))
    max_tokens = max(16, min(int(max_tokens), 1024))
    nonce = uuid.uuid4().hex[:12]
    vocab = ("delta", "matrix", "kernel", "cache", "prefill", "decode", "token", "stream", "block", "vector")
    filler = " ".join(vocab[i % len(vocab)] for i in range(max(20, int(prompt_tokens * 0.72))))
    prompt = (
        f"Benchmark run {nonce}. Ignore the filler below and reply with a concise numbered list of "
        f"Apple Silicon MLX optimization tips ({max_tokens} tokens max).\n\n{filler}"
    )
    payload = {
        "model": model_id,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0.0,
        "reasoning_effort": "none",
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    root = (base_url or omlx.resolve_base_url()).rstrip("/").removesuffix("/v1")
    req = Request(
        f"{root}/v1/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers=_headers(root, has_body=True, accept="text/event-stream, application/json"),
    )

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
                finish_reason = choices[0]["finish_reason"]

    t_end = time.monotonic()
    total_s = max(t_end - t0, 1e-6)
    ttft_s = max((first_token_t - t0) if first_token_t is not None else total_s, 1e-6)
    decode_s = max(t_end - (first_token_t or t0), 1e-6)
    actual_prompt = int(usage.get("prompt_tokens") or prompt_tokens)
    actual_completion = int(usage.get("completion_tokens") or chunks)

    return {
        "model_id": model_id,
        "prompt_tokens": actual_prompt,
        "completion_tokens": actual_completion,
        "ttft_s": round(ttft_s, 3),
        "decode_s": round(decode_s, 3),
        "total_s": round(total_s, 3),
        "prefill_tps": round(actual_prompt / ttft_s, 2) if actual_prompt > 0 else 0.0,
        "decode_tps": round(actual_completion / decode_s, 2) if actual_completion > 0 else 0.0,
        "finish_reason": finish_reason,
    }


def search_hf(
    query: str,
    *,
    limit: int = 10,
    mlx_only: bool = True,
    fit_my_mac: bool = True,
    base_url: str | None = None,
) -> dict[str, Any]:
    q = quote(query, safe="")
    res = request_json(
        "GET",
        f"/admin/api/hf/search?q={q}&sort=trending&limit={int(limit)}&mlx_only={'true' if mlx_only else 'false'}",
        base_url=base_url,
        timeout=25,
    )
    if fit_my_mac and isinstance(res, dict) and isinstance(res.get("models"), list):
        try:
            limit_bytes = int(request_json("GET", "/v1/models/status", base_url=base_url, timeout=10).get("final_ceiling") or 0)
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


def quick_test(
    model_id: str,
    prompt: str,
    *,
    max_tokens: int = 256,
    thinking: bool = False,
    base_url: str | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "model": model_id,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": int(max_tokens),
    }
    if not thinking:
        payload["reasoning_effort"] = "none"
    else:
        payload["reasoning_effort"] = "high"
    t0 = time.monotonic()
    res = request_json("POST", "/v1/chat/completions", payload, base_url=base_url, timeout=180)
    msg = (res.get("choices") or [{}])[0].get("message") or {}
    return {
        "model": model_id,
        "elapsed_s": round(time.monotonic() - t0, 3),
        "content": msg.get("content", ""),
        "reasoning": msg.get("reasoning_content") or msg.get("reasoning"),
        "usage": res.get("usage"),
    }
