"""Comprehensive automated integration tests for Pi, Codex CLI, OpenCode, Claude Code, and live oMLX APIs."""

from __future__ import annotations

import io
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

from alloy import cli, harnesses, models as model_ops, omlx
from alloy.plan import ConfigurationPreviewChanged
from bench.serving.api import Client

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / "locks/manifest.json").read_text())


class HarnessIntegrationTests(unittest.TestCase):
    def test_pi_upsert_backup_and_idempotency(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            models_path = pi_dir / "models.json"
            settings_path = pi_dir / "settings.json"

            models_path.write_text(json.dumps({
                "providers": {
                    "custom": {"baseUrl": "https://example.invalid/v1", "models": [{"id": "custom-1"}]},
                    "omlx": {"baseUrl": "http://127.0.0.1:8000/v1", "models": [{"id": "user-extra-model"}]},
                }
            }))
            settings_path.write_text(json.dumps({"defaultProvider": "anthropic", "defaultModel": "claude-sonnet"}))

            env = {"PI_CODING_AGENT_DIR": str(pi_dir)}
            with patch.dict(os.environ, env, clear=False):
                before_models = models_path.read_text()
                dry = harnesses.configure_harness(MANIFEST, client="pi", model="qwen4-35b-oq6e-mtp", thinking="high", dry_run=True)
                self.assertEqual(models_path.read_text(), before_models)
                self.assertTrue(any(w["changed"] for w in dry["writes"]))

                applied = harnesses.configure_harness(
                    MANIFEST, client="pi", model="qwen4-35b-oq6e-mtp", thinking="high", make_default=False, dry_run=False,
                )
                self.assertTrue(any(w["backup"] and Path(w["backup"]).is_file() for w in applied["writes"]))

                m_after = json.loads(models_path.read_text())
                self.assertIn("custom", m_after["providers"])
                models_by_id = {m["id"]: m for m in m_after["providers"]["omlx"]["models"]}
                self.assertIn("user-extra-model", models_by_id)
                self.assertIn("qwen4-35b-oq6e-mtp", models_by_id)
                q6 = models_by_id["qwen4-35b-oq6e-mtp"]
                self.assertEqual(q6["thinkingLevelMap"]["xhigh"], "xhigh")
                self.assertIsNone(q6["thinkingLevelMap"]["minimal"])
                self.assertIsNone(q6["thinkingLevelMap"]["medium"])
                self.assertEqual(q6["compat"]["thinkingFormat"], "chat-template")
                self.assertTrue(q6["compat"]["chatTemplateKwargs"]["preserve_thinking"])

                s_after = json.loads(settings_path.read_text())
                self.assertEqual(s_after["defaultModel"], "claude-sonnet")

                second = harnesses.configure_harness(
                    MANIFEST, client="pi", model="qwen4-35b-oq6e-mtp", thinking="high", make_default=False, dry_run=True,
                )
                self.assertFalse(any(w["changed"] for w in second["writes"]))

                harnesses.configure_harness(
                    MANIFEST, client="pi", model="qwen4-35b-oq5e-mtp", thinking="xhigh", make_default=True, dry_run=False,
                )
                s_def = json.loads(settings_path.read_text())
                self.assertEqual(s_def["defaultProvider"], "omlx")
                self.assertEqual(s_def["defaultModel"], "qwen4-35b-oq5e-mtp")
                self.assertEqual(s_def["defaultThinkingLevel"], "xhigh")

                harnesses.configure_harness(
                    MANIFEST, client="pi", model="inkling-2-mini-native", thinking="high", make_default=False, dry_run=False,
                )
                ink_by_id = {m["id"]: m for m in json.loads(models_path.read_text())["providers"]["omlx"]["models"]}
                ink = ink_by_id["inkling-2-mini-native"]
                self.assertEqual(ink["compat"], {"supportsReasoningEffort": True, "thinkingFormat": "openai"})
                self.assertEqual(ink["thinkingLevelMap"], {
                    "off": "none",
                    "minimal": "minimal",
                    "low": "low",
                    "medium": "medium",
                    "high": "high",
                    "xhigh": "xhigh",
                    "max": None,
                })

    def test_per_model_chat_template_isolation_no_cross_model_leakage(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            # 1. Qwen4-style model with tokenizer-compat/chat_template.jinja
            q4_dir = models_dir / "custom-q4"
            (q4_dir / "tokenizer-compat").mkdir(parents=True)
            (q4_dir / "config.json").write_text(json.dumps({"model_type": "qwen4_moe", "max_position_embeddings": 1048576}))
            (q4_dir / "tokenizer-compat" / "chat_template.jinja").write_text(
                "{%- set enable_thinking = enable_thinking | default(none) -%}\n"
                "{%- if reasoning_effort not in ('xhigh', 'high', 'low', 'off') -%}{%- endif -%}\n"
                "{%- set preserve_thinking = preserve_thinking | default(true) -%}\n"
            )
            # 2. Inkling-style model using effort_map only (no enable_thinking, no preserve_thinking)
            ink_dir = models_dir / "custom-loop"
            ink_dir.mkdir(parents=True)
            (ink_dir / "config.json").write_text(json.dumps({"model_type": "inkling2_loop", "max_position_embeddings": 1010000}))
            (ink_dir / "chat_template.jinja").write_text(
                '{%- set effort_map = {"none": 0.0, "minimal": 0.1, "low": 0.2, "medium": 0.7, "high": 0.9, "xhigh": 0.99, "max": 0.99} -%}\n'
                "{%- set eff = reasoning_effort -%}\n"
            )
            # 3. Pure enable_thinking model (no reasoning_effort, no preserve_thinking)
            q35_dir = models_dir / "custom-toggle"
            q35_dir.mkdir(parents=True)
            (q35_dir / "config.json").write_text(json.dumps({"model_type": "qwen3_5", "max_position_embeddings": 262144}))
            (q35_dir / "chat_template.jinja").write_text("{%- if enable_thinking -%}<think>{%- endif -%}\n")

            disc = omlx.discover_models_from_disk(models_dir, base_path=root)
            by_id = {m["id"]: m for m in disc}

            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            with (
                patch.dict(os.environ, {"PI_CODING_AGENT_DIR": str(pi_dir)}, clear=False),
                patch.object(omlx, "discover_models", return_value={"source": "disk", "models": disc}),
            ):
                harnesses.sync_harnesses(MANIFEST, clients=["pi"], dry_run=False)

            saved = {m["id"]: m for m in json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["models"]}
            # Qwen4: chat-template with exact 4 efforts (no medium), preserve_thinking=True
            self.assertEqual(saved["custom-q4"]["compat"]["thinkingFormat"], "chat-template")
            self.assertIsNone(saved["custom-q4"]["thinkingLevelMap"]["medium"])
            self.assertEqual(saved["custom-q4"]["thinkingLevelMap"]["xhigh"], "xhigh")
            self.assertTrue(saved["custom-q4"]["compat"]["chatTemplateKwargs"]["preserve_thinking"])
            # Inkling: openai format, no chatTemplateKwargs, off->none, minimal->minimal, max deduplicated
            self.assertEqual(saved["custom-loop"]["compat"], {"supportsReasoningEffort": True, "thinkingFormat": "openai"})
            self.assertEqual(saved["custom-loop"]["thinkingLevelMap"]["off"], "none")
            self.assertEqual(saved["custom-loop"]["thinkingLevelMap"]["minimal"], "minimal")
            self.assertIsNone(saved["custom-loop"]["thinkingLevelMap"]["max"])
            # Toggle-only model: enable_thinking only, no reasoning_effort or preserve_thinking leaked
            self.assertEqual(saved["custom-toggle"]["compat"]["thinkingFormat"], "chat-template")
            self.assertFalse(saved["custom-toggle"]["compat"]["supportsReasoningEffort"])
            self.assertEqual(saved["custom-toggle"]["compat"]["chatTemplateKwargs"], {"enable_thinking": {"$var": "thinking.enabled"}})
            self.assertEqual(by_id["custom-q4"]["reasoning_levels"], ["off", "low", "high", "xhigh"])

    def test_opencode_and_codex_config_preserve_cloud_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            oc_path = root / "opencode.json"
            codex_dir = root / "codex"
            codex_dir.mkdir()
            codex_cfg = codex_dir / "config.toml"

            oc_path.write_text(json.dumps({"model": "minimax-coding-plan/MiniMax-M2.7", "theme": "system"}))
            codex_cfg.write_text('model = "gpt-6.2-sol"\n\n[projects."/tmp/demo"]\ntrust_level = "trusted"\n')

            env = {"OPENCODE_CONFIG_PATH": str(oc_path), "CODEX_HOME": str(codex_dir)}
            with patch.dict(os.environ, env, clear=False):
                harnesses.configure_harness(MANIFEST, client="opencode", model="qwen4-35b-oq6e-mtp", make_default=False, dry_run=False)
                oc = json.loads(oc_path.read_text())
                self.assertEqual(oc["model"], "minimax-coding-plan/MiniMax-M2.7")
                self.assertIn("qwen4-35b-oq6e-mtp", oc["provider"]["omlx"]["models"])

                before_codex = codex_cfg.read_text()
                harnesses.configure_harness(MANIFEST, client="codex-profile", model="qwen4-35b-oq6e-mtp", dry_run=False)
                self.assertEqual(codex_cfg.read_text(), before_codex)
                self.assertTrue((codex_dir / "omlx.config.toml").is_file())

    def test_launch_commands_generated_for_all_four_harnesses(self) -> None:
        for client in ("codex", "pi", "opencode", "claude"):
            with self.subTest(client=client):
                res = harnesses.build_launch_command(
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
                seen_headers: list[str | None] = []

                def fake_open(req, timeout=None):
                    seen_headers.append(req.get_header("Authorization"))
                    return io.BytesIO(payload)

                result = omlx.discover_models(base_url, manifest=MANIFEST, opener=fake_open)
                self.assertEqual(result["models"][0]["id"], "test-model")
                self.assertEqual(seen_headers[-1], f"Bearer {key}")

                model_ops.request_json("GET", "/admin/api/models", base_url=base_url, opener=fake_open)
                self.assertEqual(seen_headers[-1], f"Bearer {key}")
                self.assertEqual(Client(base_url).api_key, key)
                command = harnesses.build_launch_command(MANIFEST, client="claude", model="test-model", base_url=base_url)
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
        result = omlx.discover_models(base_url, manifest=MANIFEST, opener=lambda *_a, **_kw: io.BytesIO(payload))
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
            fake_disc = lambda *_a, **_kw: discovery
            clients = ["pi", "opencode"]
            with patch.dict(os.environ, env):
                before = harnesses.inspect_clients(MANIFEST, only_clients=clients, discover_fn=fake_disc)
                for client in clients:
                    drift = before["clients"][client]["catalog_drift"]
                    self.assertTrue(drift["auth_drift"])
                    self.assertTrue(drift["has_drift"])
                    self.assertEqual(drift["added"] + drift["removed"] + drift["updated"], [])

                preview = harnesses.sync_harnesses(MANIFEST, clients=clients, dry_run=True, discover_fn=fake_disc)
                self.assertNotIn("alloy_current", json.dumps(preview))
                settings_path.write_text(json.dumps({"auth": {"api_key": "alloy_rotated"}}))
                with self.assertRaises(ConfigurationPreviewChanged):
                    harnesses.sync_harnesses(
                        MANIFEST, clients=clients, expected_hash=preview["preview_hash"], discover_fn=fake_disc,
                    )
                self.assertIn("omlx-local", pi_path.read_text())
                self.assertIn("omlx-local", oc_path.read_text())

                applied = harnesses.sync_harnesses(MANIFEST, clients=clients, discover_fn=fake_disc)
                self.assertNotIn("alloy_rotated", json.dumps(applied))
                self.assertEqual(json.loads(pi_path.read_text())["providers"]["omlx"]["apiKey"], "alloy_rotated")
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], "alloy_rotated")
                for path in (pi_path, oc_path):
                    for secured in (path, Path(f"{path}.pre-alloy.bak"), Path(f"{path}.alloy.bak")):
                        self.assertEqual(secured.stat().st_mode & 0o777, 0o600)
                after = harnesses.inspect_clients(MANIFEST, only_clients=clients, discover_fn=fake_disc)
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

    def test_live_discovery_pruning_custom_preservation_and_bounded_backups(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            oc_path = root / "opencode.json"
            codex_dir = root / "codex"
            codex_dir.mkdir()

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
            with patch.dict(os.environ, env, clear=False):
                harnesses.configure_harness(MANIFEST, client="pi", model=None, base_url="http://127.0.0.1:1", dry_run=False)
                harnesses.configure_harness(MANIFEST, client="opencode", model=None, base_url="http://127.0.0.1:1", dry_run=False)
                codex_res = harnesses.configure_harness(
                    MANIFEST, client="codex-profile", model="meta-llama/Llama-3.3-8B-Instruct", base_url="http://127.0.0.1:1", dry_run=False,
                )

                pi_after = json.loads((pi_dir / "models.json").read_text())
                pi_by_id = {m["id"]: m for m in pi_after["providers"]["omlx"]["models"]}
                self.assertIn("user-hand-authored", pi_by_id)
                self.assertNotIn("qwen3.5-35b-optiq-4bit", pi_by_id)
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

                shutil.rmtree(llama_dir)
                sync_res = harnesses.sync_harnesses(MANIFEST, base_url="http://127.0.0.1:1", dry_run=False)
                self.assertEqual(set(sync_res["synced_clients"]), {"pi", "opencode", "codex-profile"})

                pi_synced = {m["id"] for m in json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["models"]}
                self.assertNotIn("meta-llama/Llama-3.3-8B-Instruct", pi_synced)
                self.assertIn("user-hand-authored", pi_synced)
                self.assertIn("qwen4-35b-oq6e-mtp", pi_synced)

                baks = sorted(p.name for p in pi_dir.glob("models.json*.bak"))
                self.assertEqual(baks, ["models.json.alloy.bak", "models.json.pre-alloy.bak"])

    def test_harness_inspection_and_catalog_drift(self) -> None:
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

            env = {
                "OMLX_MODEL_DIR": str(models_dir),
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "CODEX_HOME": str(root / "codex"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            raw_versions = {
                "codex": "codex-cli 0.174.0",
                "pi": "1.8.0",
                "opencode": "1.3.2",
                "claude": "2.1.329 (Claude Code)",
            }
            with patch.dict(os.environ, env, clear=False):
                collected = harnesses.inspect_clients(
                    MANIFEST,
                    base_url="http://127.0.0.1:1",
                    binary_finder=lambda name: str(root / name),
                    version_reader=lambda path: raw_versions[Path(path).name],
                )
                self.assertEqual(set(collected["clients"]), {"codex", "pi", "opencode", "claude"})
                pi = collected["clients"]["pi"]

                for cid, client in collected["clients"].items():
                    self.assertEqual(client["version"], raw_versions[cid])
                    self.assertEqual(client["clean_version"], harnesses.parse_semver(raw_versions[cid]))
                    self.assertEqual(client["update_command"], harnesses.get_harness(cid).update_command(client["binary"]))

                self.assertEqual(pi["display_name"], "Pi")
                self.assertTrue(pi["catalog_drift"]["has_drift"])
                self.assertEqual(pi["catalog_drift"]["removed"], ["qwen4-35b-oq5e-mtp"])
                self.assertEqual(pi["catalog_drift"]["updated"], ["qwen4-35b-oq6e-mtp"])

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
            with patch.dict(os.environ, env, clear=False):
                os.environ.pop("OMLX_API_KEY", None)
                harnesses.configure_harness(MANIFEST, client="pi", base_url="http://127.0.0.1:8000", dry_run=False)
                harnesses.configure_harness(MANIFEST, client="opencode", base_url="http://127.0.0.1:8000", dry_run=False)
                self.assertEqual(json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"], local_key)
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], local_key)

                remote_status = harnesses.inspect_clients(MANIFEST, base_url="https://remote.example", binary_finder=lambda _n: None)
                self.assertTrue(remote_status["clients"]["pi"]["catalog_drift"]["auth_drift"])
                self.assertTrue(remote_status["clients"]["opencode"]["catalog_drift"]["auth_drift"])

                harnesses.sync_harnesses(MANIFEST, clients=["pi", "opencode"], base_url="https://remote.example", dry_run=False)
                pi_remote = json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]
                oc_remote = json.loads(oc_path.read_text())["provider"]["omlx"]["options"]
                self.assertEqual(pi_remote["baseUrl"], "https://remote.example/v1")
                self.assertEqual(pi_remote["apiKey"], "omlx-local")
                self.assertEqual(oc_remote["baseURL"], "https://remote.example/v1")
                self.assertNotIn("apiKey", oc_remote)

                with patch.dict(os.environ, {"OMLX_API_KEY": "remote-secret"}, clear=False):
                    harnesses.sync_harnesses(MANIFEST, clients=["pi", "opencode"], base_url="https://remote.example", dry_run=False)
                self.assertEqual(json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"], "remote-secret")
                self.assertEqual(json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"], "remote-secret")


if __name__ == "__main__":
    unittest.main()
