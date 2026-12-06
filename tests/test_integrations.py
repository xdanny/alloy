"""Comprehensive automated integration tests for T3 Code, Pi, Codex CLI, OpenCode, Claude Code, and live oMLX APIs."""

from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

from codex_mlx import studio

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / "locks/manifest.json").read_text())


class HarnessIntegrationTests(unittest.TestCase):
    def test_pi_and_t3_code_upsert_backup_and_idempotency(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            models_path = pi_dir / "models.json"
            settings_path = pi_dir / "settings.json"
            t3_path = root / "t3-settings.json"

            # Seed pre-existing user providers & settings that MUST be preserved
            models_path.write_text(json.dumps({
                "providers": {
                    "custom": {"baseUrl": "https://example.invalid/v1", "models": [{"id": "custom-1"}]},
                    "omlx": {"baseUrl": "http://127.0.0.1:8000/v1", "models": [{"id": "user-extra-model"}]},
                }
            }))
            settings_path.write_text(json.dumps({"defaultProvider": "anthropic", "defaultModel": "claude-sonnet"}))
            t3_path.write_text(json.dumps({
                "theme": "dark",
                "providerInstances": {"pi": {"driver": "pi", "enabled": False, "usageAccess": "allowed"}},
            }))

            env = {"PI_CODING_AGENT_DIR": str(pi_dir), "T3_SETTINGS_PATH": str(t3_path)}
            with patch.dict(studio.os.environ, env, clear=False):
                # Dry-run MUST NOT mutate any file
                before_t3 = t3_path.read_text()
                dry = studio.configure_pi(MANIFEST, model="qwen4-35b-oq6e-mtp", thinking="high", configure_t3=True, dry_run=True)
                self.assertEqual(t3_path.read_text(), before_t3)
                self.assertTrue(any(w["changed"] for w in dry["writes"]))

                # Real apply creates .bak backups, preserves unrelated provider/default/usageAccess
                applied = studio.configure_pi(MANIFEST, model="qwen4-35b-oq6e-mtp", thinking="high", configure_t3=True, make_default=False, dry_run=False)
                self.assertTrue(any(w["backup"] and Path(w["backup"]).is_file() for w in applied["writes"]))

                m_after = json.loads(models_path.read_text())
                self.assertIn("custom", m_after["providers"])
                models_by_id = {m["id"]: m for m in m_after["providers"]["omlx"]["models"]}
                self.assertIn("user-extra-model", models_by_id)
                self.assertIn("qwen4-35b-oq6e-mtp", models_by_id)
                q6 = models_by_id["qwen4-35b-oq6e-mtp"]
                self.assertEqual(q6["thinkingLevelMap"]["xhigh"], "xhigh")
                self.assertIsNone(q6["thinkingLevelMap"]["minimal"])
                self.assertEqual(q6["compat"]["thinkingFormat"], "chat-template")
                self.assertTrue(q6["compat"]["chatTemplateKwargs"]["preserve_thinking"])

                s_after = json.loads(settings_path.read_text())
                self.assertEqual(s_after["defaultModel"], "claude-sonnet")

                t3_after = json.loads(t3_path.read_text())
                self.assertEqual(t3_after["theme"], "dark")
                self.assertTrue(t3_after["providerInstances"]["pi"]["enabled"])
                self.assertEqual(t3_after["providerInstances"]["pi"]["usageAccess"], "allowed")

                # Re-running is idempotent (changed=False on all files)
                second = studio.configure_pi(MANIFEST, model="qwen4-35b-oq6e-mtp", thinking="high", configure_t3=True, make_default=False, dry_run=True)
                self.assertFalse(any(w["changed"] for w in second["writes"]))

                # Opt-in make_default updates Pi default cleanly
                studio.configure_pi(MANIFEST, model="qwen4-35b-oq5e-mtp", thinking="xhigh", configure_t3=True, make_default=True, dry_run=False)
                s_def = json.loads(settings_path.read_text())
                self.assertEqual(s_def["defaultProvider"], "omlx")
                self.assertEqual(s_def["defaultModel"], "qwen4-35b-oq5e-mtp")
                self.assertEqual(s_def["defaultThinkingLevel"], "xhigh")

    def test_opencode_claude_and_codex_config_and_mcp_safety(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            oc_path = root / "opencode.json"
            cl_path = root / "claude.json"
            codex_dir = root / "codex"
            codex_dir.mkdir()
            codex_cfg = codex_dir / "config.toml"

            oc_path.write_text(json.dumps({"model": "minimax-coding-plan/MiniMax-M2.7", "theme": "system"}))
            cl_path.write_text(json.dumps({"mcpServers": {"obsidian": {"command": "npx"}}}))
            codex_cfg.write_text(
                'model = "gpt-6.2-sol"\n\n'
                '[mcp_servers.other]\ncommand = "echo"\n\n'
                '  [mcp_servers."alloy"]\n  command = "stale"\n\n'
                '  [mcp_servers.alloy.env]\n  OMLX_BASE_URL = "http://old"\n\n'
                '  [projects."/tmp/demo"]\n  trust_level = "trusted"\n'
            )

            env = {
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "CLAUDE_CONFIG_PATH": str(cl_path),
                "CODEX_HOME": str(codex_dir),
            }
            with patch.dict(studio.os.environ, env, clear=False):
                # OpenCode model + MCP
                studio.configure_opencode(MANIFEST, model="qwen4-35b-oq6e-mtp", make_default=False, dry_run=False)
                studio.configure_mcp(client="opencode", base_url="http://127.0.0.1:8000", dry_run=False)
                oc = json.loads(oc_path.read_text())
                self.assertEqual(oc["model"], "minimax-coding-plan/MiniMax-M2.7")
                self.assertIn("qwen4-35b-oq6e-mtp", oc["provider"]["omlx"]["models"])
                self.assertEqual(oc["mcp"]["alloy"]["type"], "local")
                self.assertEqual(oc["mcp"]["alloy"]["environment"]["OMLX_BASE_URL"], "http://127.0.0.1:8000")

                # Claude Code MCP
                studio.configure_mcp(client="claude", base_url="http://127.0.0.1:8000", dry_run=False)
                cl = json.loads(cl_path.read_text())
                self.assertIn("obsidian", cl["mcpServers"])
                self.assertEqual(cl["mcpServers"]["alloy"]["type"], "stdio")

                # Codex profile (never modifies config.toml) + Codex MCP (surgical TOML update)
                before_codex = codex_cfg.read_text()
                studio.configure_codex_profile(MANIFEST, model="qwen4-35b-oq6e-mtp", dry_run=False)
                self.assertEqual(codex_cfg.read_text(), before_codex)
                self.assertTrue((codex_dir / "omlx.config.toml").is_file())

                studio.configure_mcp(client="codex", base_url="http://127.0.0.1:8000", dry_run=False)
                parsed = tomllib.loads(codex_cfg.read_text())
                self.assertEqual(parsed["model"], "gpt-6.2-sol")
                self.assertEqual(parsed["mcp_servers"]["other"]["command"], "echo")
                self.assertEqual(parsed["mcp_servers"]["alloy"]["command"], "uv")
                self.assertEqual(parsed["mcp_servers"]["alloy"]["env"]["OMLX_BASE_URL"], "http://127.0.0.1:8000")
                self.assertEqual(parsed["projects"]["/tmp/demo"]["trust_level"], "trusted")

    def test_launch_commands_generated_for_all_four_harnesses(self) -> None:
        for client in ("codex", "pi", "opencode", "claude"):
            with self.subTest(client=client):
                res = studio._build_command(
                    MANIFEST,
                    client=client,
                    model="qwen4-35b-oq6e-mtp",
                    thinking="high",
                    context_window=1_048_576,
                    base_url="http://127.0.0.1:8000",
                )
                self.assertTrue(res["shell"])
                self.assertIn("qwen4-35b-oq6e-mtp", res["shell"])

    def test_live_omlx_server_endpoints_when_running(self) -> None:
        base = os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000").rstrip("/")
        try:
            with urllib.request.urlopen(f"{base}/health", timeout=2) as resp:
                health = json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, TimeoutError, OSError):
            self.skipTest(f"oMLX not running at {base}")

        self.assertIn(health.get("status"), ("ok", "healthy"))
        with urllib.request.urlopen(f"{base}/v1/models/status", timeout=5) as resp:
            status = json.loads(resp.read().decode("utf-8"))
        self.assertGreater(status.get("model_count", 0), 0)

        # Verify live MCP handshake against running oMLX
        mcp_check = studio.verify_mcp(base_url=base)
        self.assertTrue(mcp_check["ok"], f"Live MCP verification failed: {mcp_check}")
        self.assertEqual(mcp_check["tool_count"], 9)


if __name__ == "__main__":
    unittest.main()
