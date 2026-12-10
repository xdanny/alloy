"""Agent Skill (SKILL.md) renderer and multi-harness installer for Alloy."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
import os
from pathlib import Path
from typing import Any

from alloy import omlx
from alloy.plan import ConfigPlan

SKILL_DIR_NAME = "alloy"


def resolve_harness_root(target: str) -> Path:
    """Resolve the parent config root directory for a skill target."""
    if target == "agents":
        return Path(os.getenv("ALLOY_AGENTS_SKILLS_DIR", "~/.agents/skills")).expanduser().parent
    if target == "pi":
        return Path(os.getenv("PI_CODING_AGENT_DIR", "~/.pi/agent")).expanduser()
    if target == "claude":
        return Path(os.getenv("CLAUDE_SKILLS_DIR", "~/.claude/skills")).expanduser().parent
    if target == "codex":
        return Path(os.getenv("CODEX_HOME", "~/.codex")).expanduser()
    raise ValueError(f"Unknown skill target {target!r}; choose from agents, pi, claude, codex, all")


def resolve_target_path(target: str) -> Path:
    """Resolve the SKILL.md installation path for a harness/agent skill target."""
    if target == "agents":
        root = Path(os.getenv("ALLOY_AGENTS_SKILLS_DIR", "~/.agents/skills")).expanduser()
        return root / SKILL_DIR_NAME / "SKILL.md"
    if target == "pi":
        return resolve_harness_root("pi") / "skills" / SKILL_DIR_NAME / "SKILL.md"
    if target == "claude":
        root = Path(os.getenv("CLAUDE_SKILLS_DIR", "~/.claude/skills")).expanduser()
        return root / SKILL_DIR_NAME / "SKILL.md"
    if target == "codex":
        return resolve_harness_root("codex") / "skills" / SKILL_DIR_NAME / "SKILL.md"
    raise ValueError(f"Unknown skill target {target!r}; choose from agents, pi, claude, codex, all")


def available_targets() -> tuple[str, ...]:
    return ("agents", "pi", "claude", "codex")


def render_skill(*, live_report: Mapping[str, Any] | None = None) -> str:
    """Render a concise, token-efficient SKILL.md teaching coding agents how to set up and run Alloy."""
    lines = [
        "---",
        "name: alloy",
        "description: Set up, diagnose, sync, tune, and launch local Apple Silicon MLX coding models via oMLX across Pi, Codex CLI, OpenCode, and Claude Code using the alloy CLI and MCP server.",
        "---",
        "",
        "# Alloy — Local MLX Coding Models on Apple Silicon",
        "",
        "Use `alloy` to manage local MLX models served by `oMLX` / `oMLX.app` across coding harnesses without touching cloud provider defaults.",
        "",
        "## Fast Agent Setup Workflow",
        "",
        "1. **Inspect machine state (single JSON call):**",
        "   ```bash",
        "   alloy doctor --json",
        "   ```",
        "2. **Preview one-command setup before writing files:**",
        "   ```bash",
        "   alloy init --dry-run --json",
        "   ```",
        "3. **Apply setup (auto-picks model for Mac RAM, reuses oMLX.app if present, syncs installed harnesses, registers MCP):**",
        "   ```bash",
        "   alloy init --json",
        "   ```",
        "   Add `--no-download` if models already exist or you only want harness/MCP setup.",
        "4. **Auto-repair API key or catalog drift anytime:**",
        "   ```bash",
        "   alloy doctor --fix --json",
        "   ```",
        "",
        "## Core CLI Commands (all support `--json`)",
        "",
        "- `alloy init [--dry-run] [--no-download] [--clients ...] [--no-mcp] [--skill]` — hardware-aware setup & onboarding.",
        "- `alloy serve [--profile codex-64gb|codex-36gb]` — start oMLX (or reuse running `oMLX.app` and auto-heal drifted loopback API keys).",
        "- `alloy doctor [--json] [--fix] [--check-updates]` — full diagnostic snapshot + safe self-repair.",
        "- `alloy sync [--clients pi opencode codex-profile] [--dry-run] [--expected-hash H] [--json]` — atomic harness sync.",
        "- `alloy run <pi|codex|opencode|claude> [--model MODEL] [--print] [--json] [-- ARGS]` — launch (or print exact command for) any harness with auto-selected model and pre-launch key sync.",
        "- `alloy model list|pull|load|unload|settings|tune|profile|speed|apply-specs` — full local model lifecycle.",
        "- `alloy mcp [serve|install|verify]` — run, install across harnesses, or verify the 13-tool stdio MCP server.",
        "- `alloy skill [print|install]` — print or install this skill.",
        "",
        "## Safe Edit Rules for Agents",
        "",
        "- Always preview config edits first with `--dry-run --json`, then pass `--expected-hash <preview_hash>` when committing sensitive harness syncs.",
        "- Never overwrite cloud providers or copy raw loopback API keys into shell logs (`alloy run --print` redacts keys automatically).",
        "- Respect `oMLX.app`'s shared `settings.json` (`host`, `port`, `model_dirs`, `auth.api_key`); Alloy reads it automatically.",
        "- When Alloy MCP is registered, prefer MCP tools (`alloy_status`, `alloy_list_models`, `alloy_load_model`, `alloy_update_model_settings`, `alloy_speed_check`, `alloy_sync_clients`) over manual HTTP calls.",
    ]

    if live_report is not None:
        hw = live_report.get("hardware", {})
        rec = hw.get("recommendation", {})
        ox = live_report.get("omlx", {})
        models = live_report.get("models", {}).get("discovered", [])
        harnesses_map = live_report.get("harnesses", {})
        installed = [cid for cid, data in harnesses_map.items() if data.get("installed")]
        open_issues = [i["summary"] for i in live_report.get("issues", []) if i.get("severity") in ("error", "warning")]
        lines.extend([
            "",
            "## Current Machine Snapshot",
            "",
            f"- **Hardware:** {hw.get('chip') or hw.get('arch')} ({hw.get('ram_gb')} GiB RAM) -> recommended `{rec.get('alias')}` (`{rec.get('model_profile')}` profile)",
            f"- **oMLX:** base `{ox.get('base_path')}`, url `{ox.get('base_url')}`, server `{'running' if ox.get('server_running') else 'offline'}`, app `{'installed' if ox.get('app') else 'not installed'}`",
            f"- **Local models ({len(models)}):** {', '.join(m['id'] for m in models[:8]) or 'none'}",
            f"- **Installed harnesses:** {', '.join(installed) or 'none detected'}",
            f"- **Open issues:** {'; '.join(open_issues) or 'none'}",
        ])

    return "\n".join(lines) + "\n"


def install_skill(
    *,
    targets: Sequence[str] | None = None,
    dry_run: bool = False,
    expected_hash: str | None = None,
    live_report: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Install Alloy's SKILL.md into one or more agent skill directories atomically."""
    if not targets:
        chosen = ["agents"]
    elif "all" in targets:
        chosen = []
        for t in available_targets():
            if t == "agents" or resolve_harness_root(t).exists():
                chosen.append(t)
    else:
        chosen = list(dict.fromkeys(targets))

    content = render_skill(live_report=live_report)
    installed_paths: list[str] = []
    plan = ConfigPlan(dry_run=dry_run, expected_hash=expected_hash)
    for target in chosen:
        dest = resolve_target_path(target)
        plan.write(dest, content)
        installed_paths.append(str(dest))
    return plan.finish({"targets": chosen, "paths": installed_paths})
