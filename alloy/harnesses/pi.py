"""Pi coding agent harness adapter (~/.pi/agent/{models,settings}.json)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shlex
from typing import Any

from alloy import omlx
from alloy.harnesses.base import (
    EndpointState,
    Harness,
    InspectContext,
    LaunchContext,
    SyncContext,
    compute_catalog_drift,
    resolve_provider_api_key,
)
from alloy.plan import ConfigPlan, read_json


def _pi_model_entry(info: dict[str, Any]) -> dict[str, Any]:
    slug = info["id"]
    ctx = int(info["context_window"])
    max_toks = int(info["max_tokens"])
    inputs = ["text", "image"] if info["supports_images"] else ["text"]
    ctx_label = f"{ctx // 1024}K" if ctx < 1_048_576 else f"{ctx // 1_048_576}M"
    entry: dict[str, Any] = {
        "id": slug,
        "name": f"{slug} ({ctx_label})",
        "reasoning": bool(info["supports_reasoning"]),
        "input": inputs,
        "contextWindow": ctx,
        "maxTokens": max_toks,
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
    }
    if info["supports_reasoning"]:
        levels_set = {lvl.lower() for lvl in info.get("reasoning_levels", [])}
        non_off_levels = levels_set - {"off", "none"}
        thinking_format = info.get("thinking_format") or (
            "openai" if ("inkling" in slug.lower()) else "chat-template"
        )
        off_value = "none" if (thinking_format == "openai" or "none" in levels_set) else "off"
        has_explicit_levels = bool(non_off_levels)
        thinking_map: dict[str, str | None] = {
            "off": off_value,
            "minimal": "minimal" if "minimal" in levels_set else None,
            "low": "low" if ("low" in levels_set or not has_explicit_levels) else None,
            "medium": "medium" if ("medium" in levels_set or not has_explicit_levels) else None,
            "high": "high" if ("high" in levels_set or not has_explicit_levels) else None,
            "xhigh": "xhigh" if "xhigh" in levels_set else None,
            "max": "max" if "max" in levels_set else None,
        }
        entry["thinkingLevelMap"] = thinking_map
        if thinking_format == "openai":
            entry["compat"] = {
                "supportsReasoningEffort": True,
                "thinkingFormat": "openai",
            }
        else:
            uses_enable = info.get("uses_enable_thinking", True)
            uses_effort = bool(info.get("uses_reasoning_effort") or has_explicit_levels)
            kwargs_block: dict[str, Any] = {}
            if uses_enable:
                kwargs_block["enable_thinking"] = {"$var": "thinking.enabled"}
            if uses_effort:
                kwargs_block["reasoning_effort"] = {"$var": "thinking.effort", "omitWhenOff": True}
            if info.get("preserve_thinking"):
                kwargs_block["preserve_thinking"] = True
            entry["compat"] = {
                "supportsReasoningEffort": uses_effort,
                "thinkingFormat": "chat-template",
                "chatTemplateKwargs": kwargs_block,
            }
    return entry


class PiHarness(Harness):
    id = "pi"
    sync_id = "pi"
    aliases = ("pi",)
    display_name = "Pi"
    protocol = "/v1/chat/completions"
    binary_candidates = ("/opt/homebrew/bin/pi", "/usr/local/bin/pi", "~/.local/bin/pi")
    npm_package = "@earendil-works/pi-coding-agent"
    install_hint = "npm install -g @earendil-works/pi-coding-agent"
    supports_sync = True

    def agent_dir(self) -> Path:
        return Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()

    def models_path(self) -> Path:
        return self.agent_dir() / "models.json"

    def settings_path(self) -> Path:
        return self.agent_dir() / "settings.json"

    def is_configured(self) -> bool:
        try:
            return bool(read_json(self.models_path()).get("providers", {}).get("omlx"))
        except (OSError, ValueError):
            return False

    def read_endpoint_state(self) -> EndpointState | None:
        try:
            provider = read_json(self.models_path()).get("providers", {}).get("omlx")
        except (OSError, ValueError):
            return None
        if not isinstance(provider, dict):
            return None
        base_url = str(provider.get("baseUrl") or "").strip()
        if not base_url:
            return None
        api_key = provider.get("apiKey")
        return EndpointState(base_url=base_url, api_key=api_key if isinstance(api_key, str) else None)

    def read_omlx_models(self) -> tuple[list[str], dict[str, int | None], str | None]:
        models: list[str] = []
        ctx_map: dict[str, int | None] = {}
        api_key: str | None = None
        path = self.models_path()
        if path.is_file():
            try:
                provider = read_json(path).get("providers", {}).get("omlx", {})
                if isinstance(provider, dict):
                    raw_key = provider.get("apiKey")
                    api_key = raw_key if isinstance(raw_key, str) else None
                    for item in provider.get("models", []):
                        if isinstance(item, dict) and item.get("id"):
                            models.append(item["id"])
                            ctx_map[item["id"]] = item.get("contextWindow")
            except (OSError, ValueError):
                pass
        return models, ctx_map, api_key

    def plan_sync(self, plan: ConfigPlan, ctx: SyncContext) -> dict[str, Any]:
        _, openai_url, _ = omlx.normalize_urls(ctx.base_url)
        models_path = self.models_path()
        settings_path = self.settings_path()

        updated_models = plan.read_json(models_path)
        raw_omlx = updated_models.get("providers", {}).get("omlx")
        existing_omlx = raw_omlx if isinstance(raw_omlx, dict) else {}
        existing_list = [m for m in existing_omlx.get("models", []) if isinstance(m, dict) and "id" in m]

        target_infos = self._target_models(ctx)
        prune_pool = self._prune_pool(ctx.manifest, models_path)

        by_id: dict[str, dict[str, Any]] = {}
        for item in existing_list:
            mid = item["id"]
            if mid in target_infos or mid not in prune_pool:
                by_id[mid] = dict(item)
        for mid, info in target_infos.items():
            by_id[mid] = _pi_model_entry(info)

        omlx_provider = dict(existing_omlx)
        effective_key = resolve_provider_api_key(omlx_provider.get("apiKey"), ctx.base_url)
        omlx_provider.update({
            "baseUrl": openai_url,
            "api": "openai-completions",
            "apiKey": effective_key,
            "authHeader": True,
            "models": list(by_id.values()),
        })
        updated_models.setdefault("providers", {})["omlx"] = omlx_provider

        existing_settings = plan.read_json(settings_path)
        updated_settings = json.loads(json.dumps(existing_settings))
        initial_model = None if existing_settings.get("defaultModel") else ctx.initial_model
        effective_model = ctx.model or initial_model or next(iter(target_infos), None)
        if effective_model and (ctx.make_default or not existing_settings.get("defaultModel")):
            updated_settings.update({
                "defaultProvider": "omlx",
                "defaultModel": effective_model,
                "defaultThinkingLevel": ctx.thinking,
            })
        elif ctx.model is not None and existing_settings.get("defaultProvider") == "omlx":
            updated_settings["defaultThinkingLevel"] = ctx.thinking

        plan.write(models_path, json.dumps(updated_models, indent=2) + "\n", private_json=True)
        plan.write(settings_path, json.dumps(updated_settings, indent=2) + "\n")
        plan.managed_ids.append((self.sync_id, list(target_infos), models_path))

        warnings: list[str] = []
        live_ids = {m["id"] for m in ctx.discovered_models}
        if settings_path.is_file():
            try:
                ps = plan.read_json(settings_path)
                if ps.get("defaultProvider") == "omlx" and ps.get("defaultModel") and ps["defaultModel"] not in live_ids:
                    warnings.append(f"Pi default model omlx/{ps['defaultModel']} is no longer on disk.")
            except (OSError, ValueError):
                pass

        return {
            "client": self.id,
            "agent_dir": str(self.agent_dir()),
            "model": effective_model,
            "thinking": ctx.thinking,
            "make_default": ctx.make_default,
            "managed_models": sorted(target_infos.keys()),
            "warnings": warnings,
        }

    def inspect(self, ctx: InspectContext) -> dict[str, Any]:
        binary, version = self._resolve_binary_and_version(ctx)
        models_path = self.models_path()
        settings_path = self.settings_path()
        omlx_models, ctx_map, api_key = self.read_omlx_models()

        default_str: str | None = None
        default_omlx_slug: str | None = None
        thinking: str | None = None
        if settings_path.is_file():
            try:
                ps = read_json(settings_path)
                prov = ps.get("defaultProvider")
                mod = ps.get("defaultModel")
                default_str = f"{prov}/{mod}" if prov and mod else mod
                if prov == "omlx" and mod:
                    default_omlx_slug = str(mod)
                thinking = ps.get("defaultThinkingLevel")
            except (OSError, ValueError):
                pass

        drift = None
        if ctx.default_model and default_str and default_str != f"omlx/{ctx.default_model}":
            drift = f"Configured for {default_str}; server default is {ctx.default_model}."

        catalog_drift = (
            compute_catalog_drift(
                configured_ctx=ctx_map,
                discovered_by_id=ctx.discovered_by_id,
                managed_pool=self._prune_pool(ctx.manifest, models_path),
                default_omlx_slug=default_omlx_slug,
                configured_api_key=api_key,
                expected_api_key=ctx.resolved_api_key,
                is_loopback=omlx.is_loopback_url(ctx.base_url),
            )
            if omlx_models
            else None
        )

        return {
            "id": self.id,
            "display_name": self.display_name,
            "binary": binary,
            "installed": binary is not None,
            "version": version,
            "protocol": self.protocol,
            "install_hint": self.install_hint,
            "config_paths": [str(models_path), str(settings_path)],
            "configured": bool(omlx_models),
            "omlx_models": omlx_models,
            "current_default": default_str,
            "current_thinking": thinking,
            "drift": drift,
            "catalog_drift": catalog_drift,
            "install_steps": [
                "1. Install the Pi coding agent harness: `npm install -g @earendil-works/pi-coding-agent`",
                "2. Run `alloy sync --clients pi` to sync local oMLX models into `~/.pi/agent/models.json`.",
            ],
        }

    def build_launch_command(self, ctx: LaunchContext) -> dict[str, Any]:
        pi_bin = (ctx.binary_finder(self.id) if ctx.binary_finder else self.find_binary()) or "pi"
        argv = [pi_bin, "--model", f"omlx/{ctx.model}", "--thinking", ctx.thinking]
        extra = list(ctx.extra_args)
        if extra and extra[0] == "--":
            extra = extra[1:]
        argv.extend(extra)
        shell = shlex.join(argv)
        return {
            "client": self.id,
            "argv": argv,
            "env": {},
            "shell": shell,
            "raw_shell": shell,
            "cwd": ctx.cwd,
        }
