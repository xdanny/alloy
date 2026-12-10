"""Codex CLI coding harness adapter (~/.codex/{omlx.config.toml,config.toml})."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import tomllib
from typing import Any

from alloy import omlx
from alloy.harnesses.base import (
    Harness,
    InspectContext,
    LaunchContext,
    SyncContext,
    compute_catalog_drift,
    shell_api_key,
)
from alloy.plan import ConfigPlan, ConfigurationPreviewChanged, read_json


def _codex_model_entry(info: dict[str, Any], thinking: str) -> dict[str, Any]:
    slug = info["id"]
    ctx = int(info["context_window"])
    ctx_label = f"{ctx // 1024}K" if ctx < 1_048_576 else f"{ctx // 1_048_576}M"
    supported_levels = [lvl for lvl in info.get("reasoning_levels", []) if lvl in ("low", "medium", "high", "xhigh")]
    if info["supports_reasoning"] and not supported_levels:
        supported_levels = ["low", "medium", "high", "xhigh"]
    default_level = thinking if thinking in supported_levels else (supported_levels[-1] if supported_levels else "medium")
    return {
        "slug": slug,
        "display_name": slug,
        "description": f"Local MLX model served by oMLX ({ctx_label} context).",
        "default_reasoning_level": default_level,
        "supported_reasoning_levels": [
            {"effort": lvl, "description": f"{lvl.title()} reasoning effort"}
            for lvl in supported_levels
        ],
        "context_window": ctx,
        "shell_type": "shell_command",
        "visibility": "list",
        "supported_in_api": True,
        "input_modalities": ["text", "image"] if info["supports_images"] else ["text"],
        "supports_reasoning_summaries": False,
    }


def _is_alloy_mcp_table(header: str) -> bool:
    stripped = header.strip()
    if not (stripped.startswith("[") and stripped.endswith("]") and not stripped.startswith("[[")):
        return False
    try:
        parsed = tomllib.loads(f"{stripped}\n_k = 1\n")
    except tomllib.TOMLDecodeError:
        return False
    mcp = parsed.get("mcp_servers")
    return isinstance(mcp, dict) and "alloy" in mcp


class CodexHarness(Harness):
    id = "codex"
    sync_id = "codex-profile"
    aliases = ("codex", "codex-profile")
    display_name = "Codex CLI"
    protocol = "/v1/responses"
    binary_candidates = ("/opt/homebrew/bin/codex", "/usr/local/bin/codex", "~/.local/bin/codex")
    npm_package = "@openai/codex"
    install_hint = "npm install -g @openai/codex"
    supports_sync = True
    supports_mcp = True

    def codex_home(self) -> Path:
        return Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()

    def profile_path(self) -> Path:
        return self.codex_home() / "omlx.config.toml"

    def config_path(self) -> Path:
        return self.codex_home() / "config.toml"

    def is_configured(self) -> bool:
        return self.profile_path().is_file()

    def plan_sync(self, plan: ConfigPlan, ctx: SyncContext) -> dict[str, Any]:
        _, openai_url, _ = omlx.normalize_urls(ctx.base_url)
        codex_home = self.codex_home()
        profile_path = self.profile_path()
        endpoint_hash = hashlib.sha256(openai_url.encode("utf-8")).hexdigest()[:12]
        catalog_path = codex_home / f"omlx-codex-models-{endpoint_hash}.json"

        existing_defaults: dict[str, str] = {}
        extra_lines: list[str] = []
        if (before := plan.read(profile_path)) is not None:
            in_owned_table = False
            at_root = True
            profile_lines = iter(before.splitlines())
            for line in profile_lines:
                stripped = line.strip()
                if stripped.startswith("["):
                    at_root = False
                    in_owned_table = stripped == "[model_providers.omlx]"
                    if not in_owned_table:
                        extra_lines.append(line)
                    continue
                if in_owned_table:
                    continue
                if at_root:
                    setting = re.match(
                        r"""^(['"]?)(model|model_reasoning_effort|model_provider|model_catalog_json|model_context_window)\1\s*=\s*""",
                        stripped,
                    )
                    if setting:
                        key = setting.group(2)
                        if key in ("model", "model_reasoning_effort"):
                            assignment = stripped
                            multiline = stripped[setting.end():].startswith(('"""', "'''"))
                            while True:
                                try:
                                    value = tomllib.loads(assignment)[key]
                                except tomllib.TOMLDecodeError:
                                    continuation = next(profile_lines, None) if multiline else None
                                    if continuation is None:
                                        break
                                    assignment += "\n" + continuation
                                else:
                                    if isinstance(value, str):
                                        existing_defaults[key] = value
                                    break
                        continue
                if stripped:
                    extra_lines.append(line)

        target_infos = {info["id"]: dict(info) for info in ctx.discovered_models}
        existing_model = existing_defaults.get("model")
        existing_effort = existing_defaults.get("model_reasoning_effort")
        effective_model = ctx.model or existing_model or ctx.initial_model or next(iter(target_infos), omlx.STARTER)
        effective_thinking = ctx.thinking if ctx.model is not None else (existing_effort or ctx.thinking)

        if effective_model and effective_model not in target_infos:
            target_infos[effective_model] = omlx.model_entry_fallback(
                effective_model, ctx.manifest, context_window=ctx.context_window,
            )
        elif effective_model and ctx.context_window:
            target_infos[effective_model] = {
                **target_infos[effective_model],
                "context_window": int(ctx.context_window),
            }

        catalog_models = [_codex_model_entry(info, effective_thinking) for info in target_infos.values()]
        catalog_text = json.dumps({"models": catalog_models}, indent=2) + "\n"

        owned_lines = [
            f"model = {json.dumps(effective_model)}",
            'model_provider = "omlx"',
            f"model_catalog_json = {json.dumps(str(catalog_path))}",
        ]
        if effective_thinking in ("low", "medium", "high", "xhigh"):
            owned_lines.append(f"model_reasoning_effort = {json.dumps(effective_thinking)}")
        if ctx.context_window:
            owned_lines.append(f"model_context_window = {int(ctx.context_window)}")
        owned_lines.extend([
            "",
            "[model_providers.omlx]",
            'name = "oMLX"',
            f"base_url = {json.dumps(openai_url)}",
            'env_key = "OMLX_API_KEY"',
        ])
        if extra_lines:
            owned_lines.extend(["", *extra_lines])
        profile_text = "\n".join(owned_lines) + "\n"

        legacy_warning = None
        base_cfg = self.config_path()
        if base_cfg.is_file():
            raw_base = base_cfg.read_text(encoding="utf-8", errors="replace")
            if re.search(r'(?m)^\s*\[profiles\.omlx\]|^\s*profile\s*=\s*"omlx"', raw_base):
                legacy_warning = (
                    f"{base_cfg} contains legacy [profiles.omlx] or profile = \"omlx\". "
                    "Codex 0.174+ requires removing it before `codex --profile omlx` will start."
                )

        plan.write(catalog_path, catalog_text)
        plan.write(profile_path, profile_text)
        plan.managed_ids.append((self.sync_id, list(target_infos), profile_path))
        return {
            "client": self.sync_id,
            "model": effective_model,
            "profile_path": str(profile_path),
            "catalog_path": str(catalog_path),
            "launch_command": f"OMLX_API_KEY={shell_api_key(ctx.base_url)} codex --profile omlx -m {shlex.quote(effective_model)}",
            "legacy_warning": legacy_warning,
            "managed_models": sorted(target_infos.keys()),
            "warnings": [],
        }

    def plan_mcp(self, plan: ConfigPlan, *, base_url: str, repo_root: Path = omlx.ROOT) -> dict[str, Any]:
        root_url, _, _ = omlx.normalize_urls(base_url)
        config_path = self.config_path()
        before = plan.read(config_path) or ""
        if before.strip():
            try:
                tomllib.loads(before)
            except tomllib.TOMLDecodeError as exc:
                if plan.expected_hash is not None:
                    raise ConfigurationPreviewChanged() from exc
                raise

        kept_lines: list[str] = []
        skipping = False
        for line in before.splitlines(keepends=True):
            stripped = line.strip()
            if stripped.startswith("[") and not stripped.startswith("#"):
                skipping = _is_alloy_mcp_table(stripped)
            if not skipping:
                kept_lines.append(line)

        cleaned = "".join(kept_lines).rstrip()
        block = (
            "[mcp_servers.alloy]\n"
            'command = "uv"\n'
            f'args = ["run", "--directory", {json.dumps(str(repo_root))}, "alloy", "mcp"]\n\n'
            "[mcp_servers.alloy.env]\n"
            f"OMLX_BASE_URL = {json.dumps(root_url)}\n"
        )
        after = (cleaned + "\n\n" + block) if cleaned else block
        parsed_after = tomllib.loads(after)
        assert "alloy" in parsed_after.get("mcp_servers", {}), "Updated TOML missing mcp_servers.alloy"
        plan.write(config_path, after)
        return {"client": "codex-mcp"}

    def inspect(self, ctx: InspectContext) -> dict[str, Any]:
        binary, version = self._resolve_binary_and_version(ctx)
        cfg_path = self.config_path()
        profile_path = self.profile_path()
        default_model = None
        mcp_registered = False
        if cfg_path.is_file():
            raw_codex = cfg_path.read_text(encoding="utf-8", errors="replace")
            mcp_registered = bool(re.search(r"^\s*\[mcp_servers\.alloy\]", raw_codex, flags=re.MULTILINE))
            for line in raw_codex.splitlines():
                m = re.match(r'^\s*model\s*=\s*"([^"]+)"', line)
                if m:
                    default_model = m.group(1)
                    break

        profile_models: list[str] = []
        ctx_map: dict[str, int | None] = {}
        profile_default: str | None = None
        if profile_path.is_file():
            raw_profile = profile_path.read_text(encoding="utf-8", errors="replace")
            if m_mod := re.search(r'(?m)^\s*model\s*=\s*"([^"]+)"', raw_profile):
                profile_default = m_mod.group(1)
            if m_cat := re.search(r'(?m)^\s*model_catalog_json\s*=\s*"([^"]+)"', raw_profile):
                cat_file = Path(m_cat.group(1)).expanduser()
                if cat_file.is_file():
                    try:
                        cat_json = read_json(cat_file)
                        for item in cat_json.get("models", []):
                            if isinstance(item, dict) and item.get("slug"):
                                profile_models.append(item["slug"])
                                ctx_map[item["slug"]] = item.get("context_window")
                    except (OSError, ValueError):
                        pass

        catalog_drift = (
            compute_catalog_drift(
                configured_ctx=ctx_map,
                discovered_by_id=ctx.discovered_by_id,
                managed_pool=self._prune_pool(ctx.manifest, profile_path),
                default_omlx_slug=profile_default,
            )
            if profile_path.is_file()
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
            "config_paths": [str(profile_path), str(cfg_path)],
            "configured": profile_path.is_file() or binary is not None,
            "profile_configured": profile_path.is_file(),
            "launch_scoped": True,
            "omlx_models": profile_models if profile_models else ctx.discovered_ids,
            "current_default": default_model,
            "drift": None,
            "catalog_drift": catalog_drift,
            "mcp_registered": mcp_registered,
            "mcp_config_path": str(cfg_path),
            "mcp_supports_auto": True,
            "note": "Launch-scoped via `omlx launch codex` or `~/.codex/omlx.config.toml` — never modifies your cloud ~/.codex/config.toml default.",
        }

    def build_launch_command(self, ctx: LaunchContext) -> dict[str, Any]:
        root_url, _, port = omlx.normalize_urls(ctx.base_url)
        host = omlx.connectable_host(omlx.urlparse(root_url).hostname)
        omlx_bin = omlx.find_binary(ctx.manifest) or "omlx"
        argv = [omlx_bin, "launch", "codex", "--model", ctx.model, "--host", host, "--port", str(port)]
        passthrough: list[str] = []
        if ctx.cwd:
            passthrough.extend(["-C", ctx.cwd])
        extra = list(ctx.extra_args)
        if extra and extra[0] == "--":
            extra = extra[1:]
        passthrough.extend(extra)
        if passthrough:
            argv.extend(["--", *passthrough])
        shell = shlex.join(argv)
        return {
            "client": self.id,
            "argv": argv,
            "env": {},
            "shell": shell,
            "raw_shell": shell,
            "cwd": ctx.cwd,
        }
