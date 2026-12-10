"""OpenCode coding harness adapter (~/.config/opencode/opencode.json)."""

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


def _opencode_model_entry(info: dict[str, Any]) -> dict[str, Any]:
    supports_images = bool(info["supports_images"])
    entry: dict[str, Any] = {
        "name": info["id"],
        "modalities": {
            "input": ["text", "image"] if supports_images else ["text"],
            "output": ["text"],
        },
        "limit": {
            "context": int(info["context_window"]),
            "output": int(info["max_tokens"]),
        },
    }
    if supports_images:
        entry["attachment"] = True
    return entry


class OpenCodeHarness(Harness):
    id = "opencode"
    sync_id = "opencode"
    aliases = ("opencode",)
    display_name = "OpenCode"
    protocol = "/v1/chat/completions"
    binary_candidates = ("~/.opencode/bin/opencode", "/opt/homebrew/bin/opencode", "~/.local/bin/opencode")
    npm_package = "opencode-ai"
    install_hint = "curl -fsSL https://opencode.ai/install | bash"
    supports_sync = True
    supports_mcp = True

    def config_path(self) -> Path:
        return Path(os.getenv("OPENCODE_CONFIG_PATH", "~/.config/opencode/opencode.json")).expanduser()

    def is_configured(self) -> bool:
        try:
            return bool(read_json(self.config_path()).get("provider", {}).get("omlx"))
        except (OSError, ValueError):
            return False

    def read_endpoint_state(self) -> EndpointState | None:
        try:
            provider = read_json(self.config_path()).get("provider", {}).get("omlx")
        except (OSError, ValueError):
            return None
        if not isinstance(provider, dict):
            return None
        options = provider.get("options") if isinstance(provider.get("options"), dict) else {}
        base_url = str(options.get("baseURL") or "").strip()
        if not base_url:
            return None
        api_key = options.get("apiKey")
        return EndpointState(base_url=base_url, api_key=api_key if isinstance(api_key, str) else None)

    def plan_sync(self, plan: ConfigPlan, ctx: SyncContext) -> dict[str, Any]:
        _, openai_url, _ = omlx.normalize_urls(ctx.base_url)
        config_path = self.config_path()

        updated = plan.read_json(config_path)
        updated.setdefault("provider", {})

        target_infos = self._target_models(ctx)
        prune_pool = self._prune_pool(ctx.manifest, config_path)

        raw_omlx = updated["provider"].get("omlx")
        existing_omlx = raw_omlx if isinstance(raw_omlx, dict) else {}
        existing_models = existing_omlx.get("models", {}) if isinstance(existing_omlx.get("models"), dict) else {}
        models_map: dict[str, Any] = {
            mid: val for mid, val in existing_models.items()
            if mid in target_infos or mid not in prune_pool
        }
        for mid, info in target_infos.items():
            models_map[mid] = _opencode_model_entry(info)

        options = dict(existing_omlx.get("options")) if isinstance(existing_omlx.get("options"), dict) else {}
        options["baseURL"] = openai_url
        effective_key = resolve_provider_api_key(options.get("apiKey"), ctx.base_url, placeholder=None)
        if effective_key:
            options["apiKey"] = effective_key
        else:
            options.pop("apiKey", None)

        updated["provider"]["omlx"] = {
            "npm": "@ai-sdk/openai-compatible",
            "name": "oMLX",
            "options": options,
            "models": models_map,
        }
        if ctx.make_default and ctx.model:
            updated["model"] = f"omlx/{ctx.model}"

        plan.write(config_path, json.dumps(updated, indent=2) + "\n", private_json=True)
        plan.managed_ids.append((self.sync_id, list(target_infos), config_path))

        warnings: list[str] = []
        live_ids = {m["id"] for m in ctx.discovered_models}
        if config_path.is_file():
            try:
                oc = plan.read_json(config_path)
                default_m = str(oc.get("model") or "")
                if default_m.startswith("omlx/") and default_m.removeprefix("omlx/") not in live_ids:
                    warnings.append(f"OpenCode default model {default_m} is no longer on disk.")
            except (OSError, ValueError):
                pass

        return {
            "client": self.id,
            "model": ctx.model,
            "make_default": ctx.make_default,
            "managed_models": sorted(target_infos.keys()),
            "warnings": warnings,
        }

    def plan_mcp(self, plan: ConfigPlan, *, base_url: str, repo_root: Path = omlx.ROOT) -> dict[str, Any]:
        root_url, _, _ = omlx.normalize_urls(base_url)
        config_path = self.config_path()
        updated = plan.read_json(config_path)
        updated.setdefault("mcp", {})
        updated["mcp"]["alloy"] = {
            "type": "local",
            "command": ["uv", "run", "--directory", str(repo_root), "alloy", "mcp"],
            "environment": {"OMLX_BASE_URL": root_url},
            "enabled": True,
        }
        plan.write(config_path, json.dumps(updated, indent=2) + "\n", private_json=True)
        return {"client": "opencode-mcp"}

    def inspect(self, ctx: InspectContext) -> dict[str, Any]:
        binary, version = self._resolve_binary_and_version(ctx)
        config_path = self.config_path()
        omlx_models: list[str] = []
        ctx_map: dict[str, int | None] = {}
        default_model: str | None = None
        default_omlx_slug: str | None = None
        mcp_registered = False
        api_key: str | None = None

        if config_path.is_file():
            try:
                cfg = read_json(config_path)
                default_model = cfg.get("model")
                if isinstance(default_model, str) and default_model.startswith("omlx/"):
                    default_omlx_slug = default_model.removeprefix("omlx/")
                provider = cfg.get("provider", {}).get("omlx", {})
                if isinstance(provider, dict):
                    options = provider.get("options")
                    if isinstance(options, dict):
                        raw_key = options.get("apiKey")
                        api_key = raw_key if isinstance(raw_key, str) else None
                    models_dict = provider.get("models", {})
                    if isinstance(models_dict, dict):
                        for mid, mobj in models_dict.items():
                            omlx_models.append(mid)
                            ctx_map[mid] = (mobj.get("limit") or {}).get("context") if isinstance(mobj, dict) else None
                mcp_registered = isinstance(cfg.get("mcp", {}).get("alloy"), dict)
            except (OSError, ValueError):
                pass

        catalog_drift = (
            compute_catalog_drift(
                configured_ctx=ctx_map,
                discovered_by_id=ctx.discovered_by_id,
                managed_pool=self._prune_pool(ctx.manifest, config_path),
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
            "config_paths": [str(config_path)],
            "configured": bool(omlx_models),
            "omlx_models": omlx_models,
            "current_default": default_model,
            "drift": None,
            "catalog_drift": catalog_drift,
            "mcp_registered": mcp_registered,
            "mcp_config_path": str(config_path),
            "mcp_supports_auto": True,
            "note": "Adds/updates provider.omlx cleanly; preserves custom entries and your existing default model unless 'Make default' is checked.",
        }

    def build_launch_command(self, ctx: LaunchContext) -> dict[str, Any]:
        oc_bin = (ctx.binary_finder(self.id) if ctx.binary_finder else self.find_binary()) or "opencode"
        argv = [oc_bin, "--model", f"omlx/{ctx.model}"]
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
