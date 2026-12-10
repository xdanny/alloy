"""Claude Code coding harness adapter (~/.claude.json MCP + launch-scoped Anthropic env)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shlex
from typing import Any

from alloy import omlx
from alloy.harnesses.base import (
    Harness,
    InspectContext,
    LaunchContext,
    shell_api_key,
)
from alloy.plan import ConfigPlan, read_json


class ClaudeHarness(Harness):
    id = "claude"
    sync_id = "claude"
    aliases = ("claude",)
    display_name = "Claude Code"
    protocol = "/v1/messages"
    binary_candidates = ("~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude")
    npm_package = "@anthropic-ai/claude-code"
    install_hint = "npm install -g @anthropic-ai/claude-code"
    supports_sync = False
    supports_mcp = True

    def config_path(self) -> Path:
        return Path(os.getenv("CLAUDE_CONFIG_PATH", "~/.claude.json")).expanduser()

    def plan_mcp(self, plan: ConfigPlan, *, base_url: str, repo_root: Path = omlx.ROOT) -> dict[str, Any]:
        root_url, _, _ = omlx.normalize_urls(base_url)
        config_path = self.config_path()
        updated = plan.read_json(config_path)
        updated.setdefault("mcpServers", {})
        updated["mcpServers"]["alloy"] = {
            "type": "stdio",
            "command": "uv",
            "args": ["run", "--directory", str(repo_root), "alloy", "mcp"],
            "env": {"OMLX_BASE_URL": root_url},
        }
        plan.write(config_path, json.dumps(updated, indent=2) + "\n")
        return {"client": "claude-mcp"}

    def inspect(self, ctx: InspectContext) -> dict[str, Any]:
        binary, version = self._resolve_binary_and_version(ctx)
        config_path = self.config_path()
        mcp_registered = False
        if config_path.is_file():
            try:
                mcp_registered = isinstance(read_json(config_path).get("mcpServers", {}).get("alloy"), dict)
            except (OSError, ValueError):
                pass
        return {
            "id": self.id,
            "display_name": self.display_name,
            "binary": binary,
            "installed": binary is not None,
            "version": version,
            "protocol": self.protocol,
            "install_hint": self.install_hint,
            "config_paths": [str(config_path)],
            "configured": binary is not None,
            "launch_scoped": True,
            "omlx_models": ctx.discovered_ids,
            "current_default": None,
            "drift": None,
            "catalog_drift": None,
            "mcp_registered": mcp_registered,
            "mcp_config_path": str(config_path),
            "mcp_supports_auto": True,
            "note": "Uses Anthropic /v1/messages via `omlx launch claude` (disables LSP tool to preserve KV prefix cache; sets auto-compact window for 100K-1M).",
        }

    def build_launch_command(self, ctx: LaunchContext) -> dict[str, Any]:
        root_url, _, port = omlx.normalize_urls(ctx.base_url)
        omlx_bin = omlx.find_binary(ctx.manifest) or "omlx"
        argv = [omlx_bin, "launch", "claude", "--model", ctx.model, "--port", str(port)]
        if ctx.opus_model:
            argv.extend(["--opus", ctx.opus_model])
        if ctx.sonnet_model:
            argv.extend(["--sonnet", ctx.sonnet_model])
        if ctx.haiku_model:
            argv.extend(["--haiku", ctx.haiku_model])
        if ctx.cross_session:
            argv.append("--cross-session")
        extra = list(ctx.extra_args)
        if extra and extra[0] == "--":
            extra = extra[1:]
        if extra:
            argv.extend(["--", *extra])
        shell = shlex.join(argv)

        claude_bin = (ctx.binary_finder(self.id) if ctx.binary_finder else self.find_binary()) or "claude"
        env: dict[str, str] = {
            "ANTHROPIC_BASE_URL": root_url,
            "ANTHROPIC_AUTH_TOKEN": omlx.resolve_api_key(root_url) or "omlx",
            "ANTHROPIC_API_KEY": "",
            "ANTHROPIC_MODEL": ctx.model,
            "ANTHROPIC_DEFAULT_OPUS_MODEL": ctx.opus_model or ctx.model,
            "ANTHROPIC_DEFAULT_SONNET_MODEL": ctx.sonnet_model or ctx.model,
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": ctx.haiku_model or ctx.model,
            "CLAUDE_CODE_SUBAGENT_MODEL": ctx.haiku_model or ctx.sonnet_model or ctx.opus_model or ctx.model,
            "CLAUDE_CODE_ATTRIBUTION_HEADER": "0",
            "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
            "API_TIMEOUT_MS": "3000000",
            "CLAUDE_CODE_MAX_CONTEXT_TOKENS": str(ctx.context_window),
        }
        if 100_000 <= ctx.context_window <= 1_000_000:
            env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = str(ctx.context_window)
        if not ctx.cross_session:
            env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env_prefix = " ".join(
            f"{k}={shell_api_key(root_url, ctx.repo_root)}" if k == "ANTHROPIC_AUTH_TOKEN" else f"{k}={shlex.quote(v)}"
            for k, v in env.items()
        )
        raw_parts = [
            shlex.quote(claude_bin),
            "--disallowedTools", "LSP",
            "--settings", "'{\"useAutoModeDuringPlan\":false}'",
            *(shlex.quote(arg) for arg in extra),
        ]
        raw_shell = f"{env_prefix} {' '.join(raw_parts)}"
        return {
            "client": self.id,
            "argv": argv,
            "env": env,
            "shell": shell,
            "raw_shell": raw_shell,
            "cwd": ctx.cwd,
        }
