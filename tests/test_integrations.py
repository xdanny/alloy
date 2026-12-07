"""Comprehensive automated integration tests for T3 Code, Pi, Codex CLI, OpenCode, Claude Code, and live oMLX APIs."""

from __future__ import annotations

import io
import json
import os
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

from alloy import cli, mcp_server, studio
from bench.serving.api import Client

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

    def test_local_key_authenticates_python_callers(self) -> None:
        base_url = "http://127.0.0.1:8000"
        with tempfile.TemporaryDirectory() as tmp:
            key = cli._ensure_loopback_admin_auth(tmp, "localhost", {})
            env = {"OMLX_BASE_PATH": tmp, "OMLX_API_KEY": "", "OMLX_BASE_URL": base_url}
            payload = b'{"models": [{"id": "test-model"}]}'
            with patch.dict(os.environ, env):
                with patch.object(studio, "urlopen", return_value=io.BytesIO(payload)) as http:
                    result = studio.discover_local_models(base_url, manifest=MANIFEST)
                    self.assertEqual(result["models"][0]["id"], "test-model")
                    self.assertEqual(http.call_args.args[0].get_header("Authorization"), f"Bearer {key}")
                with patch.object(mcp_server, "urlopen", return_value=io.BytesIO(payload)) as http:
                    mcp_server._omlx("GET", "/admin/api/models")
                    self.assertEqual(http.call_args.args[0].get_header("Authorization"), f"Bearer {key}")
                self.assertEqual(Client(base_url).api_key, key)
                command = studio._build_command(MANIFEST, client="claude", model="test-model", base_url=base_url)
                self.assertEqual(command["env"]["ANTHROPIC_AUTH_TOKEN"], key)
                self.assertNotIn(key, command["shell"])
                self.assertNotIn(key, command["raw_shell"])

    def test_discover_local_models_filters_omlx_virtual_helper_and_non_chat_entries(self) -> None:
        base_url = "http://127.0.0.1:8000"
        payload = json.dumps({
            "models": [
                {"id": "qwen4-35b-oq6e-mtp", "model_type": "llm", "model_path": "/models/qwen4"},
                {"id": "markitdown", "virtual": True, "model_path": "builtin://markitdown", "model_type": "llm"},
                {"id": "draft-helper", "is_helper": True, "model_path": "/models/draft", "model_type": "llm"},
                {"id": "hidden-model", "is_hidden": True, "model_path": "/models/hidden", "model_type": "llm"},
                {"id": "bge-embed", "model_type": "embedding", "model_path": "/models/bge"},
                {"id": "whisper-v3", "model_type": "asr", "model_path": "/models/whisper"},
            ]
        }).encode("utf-8")
        with patch.object(studio, "urlopen", return_value=io.BytesIO(payload)):
            result = studio.discover_local_models(base_url, manifest=MANIFEST)
        self.assertEqual([m["id"] for m in result["models"]], ["qwen4-35b-oq6e-mtp"])

    def test_key_drift_sync_and_preview_hash(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pi_dir = root / "pi"
            pi_dir.mkdir()
            pi_path = pi_dir / "models.json"
            oc_path = root / "opencode.json"
            pi_path.write_text(json.dumps({"providers": {"omlx": {
                "apiKey": "omlx-local", "models": [{"id": "test-model", "contextWindow": 8000}],
            }}}))
            oc_path.write_text(json.dumps({"provider": {"omlx": {
                "options": {"apiKey": "omlx-local"}, "models": {"test-model": {"limit": {"context": 8000}}},
            }}}))
            settings_path = root / "settings.json"
            settings_path.write_text(json.dumps({"auth": {"api_key": "alloy_current"}}))
            env = {
                "OMLX_BASE_PATH": tmp, "OMLX_API_KEY": "", "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path), "CODEX_HOME": str(root / "codex"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            discovery = {"source": "test", "models": [{
                "id": "test-model", "context_window": 8000, "max_tokens": 1024,
                "supports_images": False, "supports_reasoning": False,
            }]}
            clients = ["pi", "opencode"]
            with patch.dict(os.environ, env), patch.object(studio, "discover_local_models", return_value=discovery):
                before = studio._collect_clients(MANIFEST, only_clients=clients)
                for client in clients:
                    drift = before["clients"][client]["catalog_drift"]
                    self.assertTrue(drift["auth_drift"])
                    self.assertTrue(drift["has_drift"])
                    self.assertEqual(drift["added"] + drift["removed"] + drift["updated"], [])

                preview = studio.sync_clients(MANIFEST, clients=clients, dry_run=True)
                self.assertNotIn("alloy_current", json.dumps(preview))
                settings_path.write_text(json.dumps({"auth": {"api_key": "alloy_rotated"}}))
                with self.assertRaises(studio.ConfigurationPreviewChanged):
                    studio.sync_clients(MANIFEST, clients=clients, expected_hash=preview["preview_hash"])
                self.assertIn("omlx-local", pi_path.read_text())
                self.assertIn("omlx-local", oc_path.read_text())

                applied = studio.sync_clients(MANIFEST, clients=clients)
                self.assertNotIn("alloy_rotated", json.dumps(applied))
                self.assertEqual(json.loads(pi_path.read_text())["providers"]["omlx"]["apiKey"], "alloy_rotated")
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], "alloy_rotated")
                for path in (pi_path, oc_path):
                    for secured in (path, Path(f"{path}.pre-alloy.bak"), Path(f"{path}.alloy.bak")):
                        self.assertEqual(secured.stat().st_mode & 0o777, 0o600)
                after = studio._collect_clients(MANIFEST, only_clients=clients)
                for client in clients:
                    self.assertFalse(after["clients"][client]["catalog_drift"]["has_drift"])

    def test_live_omlx_server_endpoints_when_running(self) -> None:
        base = os.getenv("OMLX_BASE_URL", "http://127.0.0.1:8000").rstrip("/")
        try:
            with urllib.request.urlopen(f"{base}/health", timeout=2) as resp:
                health = json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, TimeoutError, OSError):
            self.skipTest(f"oMLX not running at {base}")

        self.assertIn(health.get("status"), ("ok", "healthy"))
        status = Client(base, timeout=5).json("/v1/models/status")
        self.assertGreater(status.get("model_count", 0), 0)

        # Verify live MCP handshake against running oMLX
        mcp_check = studio.verify_mcp(base_url=base)
        self.assertTrue(mcp_check["ok"], f"Live MCP verification failed: {mcp_check}")
        self.assertEqual(mcp_check["tool_count"], 13)

    def test_live_discovery_pruning_custom_preservation_and_bounded_backups(self) -> None:
        import shutil

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            oc_path = root / "opencode.json"
            codex_dir = root / "codex"
            codex_dir.mkdir()

            # Create two real model directories on disk: one Qwen4 VLM+reasoning, one plain Llama text-only
            q6_dir = models_dir / "qwen4-35b-oq6e-mtp"
            q6_dir.mkdir(parents=True)
            (q6_dir / "config.json").write_text(json.dumps({
                "model_type": "qwen4_moe",
                "max_position_embeddings": 1_048_576,
                "vision_config": {"hidden_size": 1024},
            }))
            llama_dir = models_dir / "meta-llama" / "Llama-3.3-8B-Instruct"
            llama_dir.mkdir(parents=True)
            (llama_dir / "config.json").write_text(json.dumps({
                "model_type": "llama",
                "max_position_embeddings": 131_072,
            }))

            # Pre-seed Pi & OpenCode with a deleted manifest slug AND a user custom entry
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "http://127.0.0.1:1/v1",
                        "models": [
                            {"id": "user-hand-authored"},
                            {"id": "qwen3.5-35b-optiq-4bit"},
                        ],
                    }
                }
            }))
            oc_path.write_text(json.dumps({
                "model": "anthropic/claude-sonnet",
                "provider": {
                    "omlx": {
                        "npm": "@ai-sdk/openai-compatible",
                        "options": {"baseURL": "http://127.0.0.1:1/v1"},
                        "models": {"user-oc-custom": {"name": "user-oc-custom"}},
                    }
                },
            }))

            env = {
                "OMLX_MODEL_DIR": str(models_dir),
                "OMLX_BASE_PATH": str(root / "omlx-base"),
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "CODEX_HOME": str(codex_dir),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with patch.dict(studio.os.environ, env, clear=False):
                # Sync Pi, OpenCode, Codex against unreachable URL -> disk discovery
                studio.configure_pi(MANIFEST, model=None, base_url="http://127.0.0.1:1", dry_run=False)
                studio.configure_opencode(MANIFEST, model=None, base_url="http://127.0.0.1:1", dry_run=False)
                codex_res = studio.configure_codex_profile(MANIFEST, model="meta-llama/Llama-3.3-8B-Instruct", base_url="http://127.0.0.1:1", dry_run=False)

                pi_after = json.loads((pi_dir / "models.json").read_text())
                pi_by_id = {m["id"]: m for m in pi_after["providers"]["omlx"]["models"]}
                self.assertIn("user-hand-authored", pi_by_id)
                self.assertNotIn("qwen3.5-35b-optiq-4bit", pi_by_id)  # Deleted manifest slug pruned!
                self.assertEqual(pi_by_id["qwen4-35b-oq6e-mtp"]["contextWindow"], 1_048_576)
                self.assertTrue(pi_by_id["qwen4-35b-oq6e-mtp"]["reasoning"])
                self.assertEqual(pi_by_id["meta-llama/Llama-3.3-8B-Instruct"]["contextWindow"], 131_072)
                self.assertFalse(pi_by_id["meta-llama/Llama-3.3-8B-Instruct"]["reasoning"])
                self.assertEqual(pi_by_id["meta-llama/Llama-3.3-8B-Instruct"]["input"], ["text"])
                self.assertNotIn("compat", pi_by_id["meta-llama/Llama-3.3-8B-Instruct"])

                oc_after = json.loads(oc_path.read_text())
                self.assertIn("user-oc-custom", oc_after["provider"]["omlx"]["models"])
                self.assertIn("meta-llama/Llama-3.3-8B-Instruct", oc_after["provider"]["omlx"]["models"])
                self.assertEqual(oc_after["model"], "anthropic/claude-sonnet")

                codex_cat = json.loads(Path(codex_res["catalog_path"]).read_text())
                codex_slugs = {m["slug"] for m in codex_cat["models"]}
                self.assertIn("meta-llama/Llama-3.3-8B-Instruct", codex_slugs)
                self.assertIn("qwen4-35b-oq6e-mtp", codex_slugs)

                # Delete HF model from disk & sync_clients -> pruned everywhere, custom preserved, bounded backups
                shutil.rmtree(llama_dir)
                sync_res = studio.sync_clients(MANIFEST, base_url="http://127.0.0.1:1", dry_run=False)
                self.assertEqual(set(sync_res["synced_clients"]), {"pi", "opencode", "codex-profile"})

                pi_synced = {m["id"] for m in json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["models"]}
                self.assertNotIn("meta-llama/Llama-3.3-8B-Instruct", pi_synced)
                self.assertIn("user-hand-authored", pi_synced)
                self.assertIn("qwen4-35b-oq6e-mtp", pi_synced)

                # Bounded backups: only .pre-alloy.bak and .alloy.bak (never timestamped spam)
                baks = sorted(p.name for p in pi_dir.glob("models.json*.bak"))
                self.assertEqual(baks, ["models.json.alloy.bak", "models.json.pre-alloy.bak"])

    def test_t3_metaharness_split_and_catalog_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            (models_dir / "qwen4-35b-oq6e-mtp").mkdir(parents=True)
            (models_dir / "qwen4-35b-oq6e-mtp" / "config.json").write_text(json.dumps({"model_type": "qwen4_moe", "max_position_embeddings": 1_048_576}))

            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {"omlx": {"models": [
                    {"id": "qwen4-35b-oq6e-mtp", "contextWindow": 262144},
                    {"id": "qwen4-35b-oq5e-mtp", "contextWindow": 262144},
                ]}}
            }))
            t3_path = root / "t3-settings.json"
            t3_path.write_text(json.dumps({
                "providerInstances": {
                    "pi": {"driver": "pi", "enabled": True, "usageAccess": "allowed"},
                    "codex": {"driver": "codex", "usageAccess": "allowed"},
                    "claudeAgent": {"driver": "claudeAgent", "enabled": False},
                }
            }))

            env = {
                "OMLX_MODEL_DIR": str(models_dir),
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "T3_SETTINGS_PATH": str(t3_path),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "CODEX_HOME": str(root / "codex"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            raw_versions = {
                "codex": "codex-cli 0.174.0",
                "t3": "t3 v0.1.15-nightly.20261206.5812",
                "pi": "1.8.0",
                "opencode": "1.3.2",
                "claude": "2.1.329 (Claude Code)",
            }
            with (
                patch.dict(studio.os.environ, env, clear=False),
                patch.object(studio, "_find_binary", side_effect=lambda name: str(root / name)),
                patch.object(studio, "_binary_version", side_effect=lambda path: raw_versions[Path(path).name]),
                patch.object(studio, "_detect_t3_app", return_value=None),
            ):
                collected = studio._collect_clients(MANIFEST, base_url="http://127.0.0.1:1")
                t3 = collected["clients"]["t3"]
                pi = collected["clients"]["pi"]

                for cid, client in collected["clients"].items():
                    self.assertEqual(client["version"], raw_versions[cid])
                    self.assertEqual(client["clean_version"], studio._parse_semver(raw_versions[cid]))
                    self.assertEqual(client["update_command"], studio._update_command(cid, client["binary"]))

                self.assertEqual(t3["display_name"], "T3 Code")
                self.assertEqual(pi["display_name"], "Pi")
                by_id = {inst["id"]: inst for inst in t3["provider_instances"]}
                self.assertTrue(by_id["pi"]["local_bridge"])
                self.assertTrue(by_id["pi"]["enabled"])
                self.assertFalse(by_id["codex"]["local_bridge"])
                self.assertTrue(by_id["codex"]["enabled"])
                self.assertFalse(by_id["claudeAgent"]["enabled"])

                # Drift detects removed qwen4-35b-oq5e-mtp + updated 262K -> 1M context window!
                self.assertTrue(pi["catalog_drift"]["has_drift"])
                self.assertEqual(pi["catalog_drift"]["removed"], ["qwen4-35b-oq5e-mtp"])
                self.assertEqual(pi["catalog_drift"]["updated"], ["qwen4-35b-oq6e-mtp"])

                # configure_t3 toggles Pi cleanly without touching cloud codex or usageAccess
                studio.configure_t3(driver="pi", enabled=False, dry_run=False)
                t3_after = json.loads(t3_path.read_text())
                self.assertFalse(t3_after["providerInstances"]["pi"]["enabled"])
                self.assertEqual(t3_after["providerInstances"]["pi"]["usageAccess"], "allowed")
                self.assertEqual(t3_after["providerInstances"]["codex"]["usageAccess"], "allowed")

    def test_switching_to_remote_endpoint_clears_managed_local_key(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            (models_dir / "qwen4-35b-oq6e-mtp").mkdir(parents=True)
            (models_dir / "qwen4-35b-oq6e-mtp" / "config.json").write_text(
                json.dumps({"model_type": "qwen4_moe", "max_position_embeddings": 1_048_576})
            )
            base_dir = root / "omlx-base"
            base_dir.mkdir()
            local_key = "alloy_local_secret_1234567890"
            (base_dir / "settings.json").write_text(json.dumps({"auth": {"api_key": local_key}}))

            pi_dir = root / "pi-agent"
            oc_path = root / "opencode.json"
            env = {
                "OMLX_BASE_PATH": str(base_dir),
                "OMLX_MODEL_DIR": str(models_dir),
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with patch.dict(studio.os.environ, env, clear=False):
                studio.os.environ.pop("OMLX_API_KEY", None)
                # 1. Configure Pi and OpenCode against loopback -> both receive local managed key
                studio.configure_pi(MANIFEST, base_url="http://127.0.0.1:8000", dry_run=False)
                studio.configure_opencode(MANIFEST, base_url="http://127.0.0.1:8000", dry_run=False)
                self.assertEqual(json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"], local_key)
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], local_key)

                # 2. Inspecting against a remote endpoint flags auth_drift for the lingering local key
                with (
                    patch.object(studio, "_find_binary", return_value=None),
                    patch.object(studio, "_detect_t3_app", return_value=None),
                ):
                    remote_status = studio._collect_clients(MANIFEST, base_url="https://remote.example")
                self.assertTrue(remote_status["clients"]["pi"]["catalog_drift"]["auth_drift"])
                self.assertTrue(remote_status["clients"]["opencode"]["catalog_drift"]["auth_drift"])

                # 3. Syncing to remote without OMLX_API_KEY clears the managed local key in both clients
                studio.sync_clients(MANIFEST, clients=["pi", "opencode"], base_url="https://remote.example", dry_run=False)
                pi_remote = json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]
                oc_remote = json.loads(oc_path.read_text())["provider"]["omlx"]["options"]
                self.assertEqual(pi_remote["baseUrl"], "https://remote.example/v1")
                self.assertEqual(pi_remote["apiKey"], "omlx-local")
                self.assertEqual(oc_remote["baseURL"], "https://remote.example/v1")
                self.assertNotIn("apiKey", oc_remote)

                # 4. Explicit OMLX_API_KEY for the remote endpoint is applied cleanly
                with patch.dict(studio.os.environ, {"OMLX_API_KEY": "remote-secret"}, clear=False):
                    studio.sync_clients(MANIFEST, clients=["pi", "opencode"], base_url="https://remote.example", dry_run=False)
                self.assertEqual(json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"], "remote-secret")
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], "remote-secret")


if __name__ == "__main__":
    unittest.main()
