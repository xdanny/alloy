"""High-signal invariant tests for locks, profiles, protocol, graders, fixtures, and CLI."""

from __future__ import annotations

import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from bench.codex.verify_fixtures import FIXTURES, verify_fixture
from bench.coding.dataset import decode_private_tests, load_selection
from bench.coding.grader import extract_code, grade
from bench.serving.api import parse_sse
from bench.serving.corpus import exact_prompt
from bench.serving.protocol_smoke import PATH, ProtocolError, read_response
from alloy import cli

ROOT = Path(__file__).resolve().parents[1]


def _load_script(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / "scripts" / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class CoreSuiteTests(unittest.TestCase):
    def test_locks_and_profiles_integrity(self):
        cfg = _load_script("configure-models")
        manifest = cfg.read_json(ROOT / "locks/manifest.json")
        self.assertTrue(all(len(m["revision"]) == 40 for m in manifest["models"]))
        self.assertTrue(all(len(d["revision"]) == 40 for d in manifest["drafts"]))
        self.assertEqual(set(cli.ALIASES.values()), {m["slug"] for m in manifest["models"]})

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # DFlash2 falls back to MTP depth 2 when draft directory is missing.
            spec64 = cfg.read_json(ROOT / "profiles/models-64gb.json")
            mtp_avail = {m["slug"] for m in manifest["models"] if m["mtp"].get("available")}
            resolved = cfg.resolve_speculative(
                "qwen4-35b-oq6e-mtp", spec64["defaults"] | spec64["models"]["qwen4-35b-oq6e-mtp"],
                root / "empty-drafts", mtp_avail,
            )
            self.assertFalse(resolved["dflash_enabled"])
            self.assertTrue(resolved["mtp_enabled"])
            self.assertEqual(resolved["mtp_fixed_depth"], 2)

            # Offline profile write never double-nests cache settings.
            servers = cfg.read_json(ROOT / "profiles/servers.json")
            cfg.apply_offline(root, {"qwen4-35b-oq5e-mtp": resolved}, servers["codex-36gb"])
            saved = cfg.read_json(root / "settings.json")
            self.assertFalse(saved["model"]["model_fallback"])
            self.assertTrue(saved["cache"]["enabled"])
            self.assertNotIn("cache", saved["cache"])

    def test_sse_corpus_and_protocol_guards(self):
        wire = io.BytesIO(b': keepalive\r\n\r\nevent: ping\ndata: {"type":"ping"}\n\ndata: [DONE]\n\n')
        self.assertEqual(list(parse_sse(wire)), [("ping", {"type": "ping"}), (None, None)])

        msgs = exact_prompt(512, "unit", lambda m: sum(len(x["content"].split()) for x in m))
        self.assertEqual(sum(len(x["content"].split()) for x in msgs), 512)

        bad_events = [
            ("response.created", {"response": {"id": "r1"}}),
            ("response.output_item.added", {"output_index": 0, "item": {"id": "fc", "type": "function_call", "status": "in_progress", "call_id": "c1", "name": "read_file", "arguments": ""}}),
            ("response.function_call_arguments.delta", {"output_index": 0, "item_id": "fc", "delta": "{"}),
            ("response.function_call_arguments.done", {"output_index": 0, "item_id": "fc", "arguments": json.dumps({"path": PATH})}),
            ("response.output_item.done", {"output_index": 0, "item": {"id": "fc", "type": "function_call", "status": "completed", "call_id": "c1", "name": "read_file", "arguments": json.dumps({"path": PATH})}}),
            ("response.completed", {"response": {"id": "r1", "status": "completed", "model": "m", "output": [{"id": "fc", "type": "function_call", "status": "completed", "call_id": "c1", "name": "read_file", "arguments": json.dumps({"path": PATH})}]}}),
        ]
        with self.assertRaisesRegex(ProtocolError, "argument JSON"):
            read_response(bad_events, "m")

    def test_livecodebench_selection_and_grader(self):
        selected = load_selection()
        self.assertEqual(len(selected), 12)
        self.assertEqual([p["difficulty"] for p in selected].count("easy"), 4)
        self.assertEqual([p["difficulty"] for p in selected].count("medium"), 6)
        self.assertEqual([p["difficulty"] for p in selected].count("hard"), 2)
        self.assertEqual(decode_private_tests('[{"input":"1","output":"2","testtype":"stdin"}]')[0]["output"], "2")

        code = extract_code("```python\nprint(int(input()) + 1)\n```")
        problem = {
            "starter_code": "",
            "metadata": "{}",
            "public_test_cases": '[{"input":"4\\n","output":"5\\n","testtype":"stdin"}]',
            "private_test_cases": '[{"input":"9\\n","output":"10\\n","testtype":"stdin"}]',
        }
        outcome = grade(problem, code, case_timeout=5, problem_timeout=15, memory_mib=256)
        self.assertEqual(outcome.failure_category, "passed")
        self.assertEqual(outcome.tests_passed, 2)

    def test_all_three_codex_fixtures_fail_starter_and_pass_reference(self):
        for name in FIXTURES:
            with self.subTest(fixture=name):
                starter, reference = verify_fixture(name)
                self.assertFalse(starter.passed, f"{name} starter should fail")
                self.assertTrue(reference.passed, f"{name} reference should pass")

    def test_uv_cli_pi_config_and_bench_defaults(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "models"
            (models_dir / "qwen4-35b-oq6e-mtp").mkdir(parents=True)
            (models_dir / "qwen4-35b-oq6e-mtp" / "config.json").write_text(json.dumps({
                "model_type": "qwen4_moe",
                "max_position_embeddings": 1_048_576,
            }))
            env = {
                "OMLX_MODEL_DIR": str(models_dir),
                "OMLX_BASE_URL": "http://127.0.0.1:1",
                "PI_CODING_AGENT_DIR": str(root / "pi-agent"),
                "T3_SETTINGS_PATH": str(root / "t3-settings.json"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with patch.dict(cli.os.environ, env, clear=False):
                cli.main(["pi", "--model", "qwen4-5bit", "--thinking", "high", "--configure-t3"])
            models_cfg = json.loads((root / "pi-agent/models.json").read_text())
            settings_cfg = json.loads((root / "pi-agent/settings.json").read_text())
            t3_cfg = json.loads((root / "t3-settings.json").read_text())
            self.assertEqual(settings_cfg["defaultModel"], "qwen4-35b-oq5e-mtp")
            self.assertEqual(settings_cfg["defaultThinkingLevel"], "high")
            by_id = {m["id"]: m for m in models_cfg["providers"]["omlx"]["models"]}
            self.assertEqual(by_id["qwen4-35b-oq6e-mtp"]["contextWindow"], 1_048_576)
            self.assertIn("qwen4-35b-oq5e-mtp", by_id)
            self.assertTrue(t3_cfg["providerInstances"]["pi"]["enabled"])

        # Direct `alloy serve` launches `omlx serve` directly without touching serve.sh unless --profile is passed
        with tempfile.TemporaryDirectory() as tmp:
            fake_omlx = Path(tmp) / "omlx"
            fake_omlx.write_text("#!/bin/sh\n")
            fake_omlx.chmod(0o755)
            env = {"OMLX_BIN": str(fake_omlx), "OMLX_BASE_PATH": tmp, "OMLX_API_KEY": ""}
            with patch.dict(cli.os.environ, env), \
                 patch.object(cli.os, "execvpe") as exec_mock, \
                 patch.object(cli.socket, "create_connection", side_effect=ConnectionRefusedError):
                cli.main(["serve", "--port", "8123", "--memory-guard-gb", "40"])
            settings = json.loads((Path(tmp) / "settings.json").read_text())
            self.assertTrue(settings["auth"]["api_key"].startswith("alloy_"))
            self.assertFalse(settings["auth"]["skip_api_key_verification"])
            exec_cmd = exec_mock.call_args.args[1]
            self.assertEqual(exec_cmd[0], str(fake_omlx))
            self.assertEqual(exec_cmd[1], "serve")
            self.assertIn("--memory-guard-gb", exec_cmd)
            self.assertEqual(exec_cmd[exec_cmd.index("--memory-guard-gb") + 1], "40")
            self.assertIn("--hot-cache-write-through", exec_cmd)

        with patch.object(cli, "_exec_script") as run_bench:
            cli.main(["bench", "--full", "--thinking", "on", "--max-tokens", "16384"])
        args = run_bench.call_args.args
        self.assertEqual(args[0], "benchmark.py")
        self.assertIn("--codex-launcher", args)
        self.assertEqual(args[args.index("--codex-launcher") + 1], "omlx")
        self.assertEqual(args[args.index("--codex-timeout") + 1], "180")
        self.assertEqual(args[args.index("--codex-max-turns") + 1], "12")
        self.assertEqual(args[args.index("--max-tokens") + 1], "16384")

    def test_studio_config_and_mcp_invariants(self):
        import tomllib
        from alloy import mcp_server, studio

        manifest = json.loads((ROOT / "locks/manifest.json").read_text())

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 1. Pi + T3 upsert preserves existing T3 keys (usageAccess) & Pi default unless make_default=True
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            (pi_dir / "settings.json").write_text(json.dumps({"defaultProvider": "omlx", "defaultModel": "qwen4-35b-oq6e-mtp"}))
            t3_path = root / "t3-settings.json"
            t3_path.write_text(json.dumps({"providerInstances": {"pi": {"driver": "pi", "enabled": True, "usageAccess": "allowed"}}}))

            env = {
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "T3_SETTINGS_PATH": str(t3_path),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "CODEX_HOME": str(root / "codex"),
            }
            (root / "codex").mkdir()
            (root / "opencode.json").write_text(json.dumps({"model": "minimax-coding-plan/MiniMax-M2.7"}))
            (root / "claude.json").write_text(json.dumps({"mcpServers": {"existing": {"command": "echo"}}}))
            (root / "codex/config.toml").write_text(
                'model = "gpt-6.2-sol"\n\n'
                '["mcp_servers"."alloy"]\ncommand = "old"\n\n'
                '  [projects.demo]\n  trust = "yes"\n'
            )

            with patch.dict(studio.os.environ, env, clear=False):
                studio.configure_pi(manifest, model="qwen4-35b-oq5e-mtp", configure_t3=True, make_default=False, dry_run=False)
                self.assertEqual(json.loads((pi_dir / "settings.json").read_text())["defaultModel"], "qwen4-35b-oq6e-mtp")
                t3_after = json.loads(t3_path.read_text())
                self.assertEqual(t3_after["providerInstances"]["pi"]["usageAccess"], "allowed")

                # 2. Safe MCP registration across OpenCode, Claude Code, and Codex TOML
                studio.configure_mcp(client="opencode", base_url="http://127.0.0.1:8000", dry_run=False)
                oc_after = json.loads((root / "opencode.json").read_text())
                self.assertEqual(oc_after["model"], "minimax-coding-plan/MiniMax-M2.7")
                self.assertEqual(oc_after["mcp"]["alloy"]["type"], "local")
                self.assertTrue(oc_after["mcp"]["alloy"]["enabled"])

                studio.configure_mcp(client="claude", base_url="http://127.0.0.1:8000", dry_run=False)
                cl_after = json.loads((root / "claude.json").read_text())
                self.assertIn("existing", cl_after["mcpServers"])
                self.assertEqual(cl_after["mcpServers"]["alloy"]["type"], "stdio")

                studio.configure_mcp(client="codex", base_url="http://127.0.0.1:8000", dry_run=False)
                codex_after = tomllib.loads((root / "codex/config.toml").read_text())
                self.assertEqual(codex_after["model"], "gpt-6.2-sol")
                self.assertEqual(codex_after["projects"]["demo"]["trust"], "yes")
                self.assertEqual(codex_after["mcp_servers"]["alloy"]["command"], "uv")

        # 3. MCP server exposes all 9 expected tools and refuses to guess specs for unknown checkpoints
        tool_names = {t["name"] for t in mcp_server.TOOLS}
        self.assertEqual(tool_names, studio.EXPECTED_MCP_TOOLS)
        unknown_spec = mcp_server._suggested_specs_for("random-org/mystery-7b-4bit", guard_gb=48.0)
        self.assertIsNone(unknown_spec)


if __name__ == "__main__":
    unittest.main()
