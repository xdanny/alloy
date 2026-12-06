"""Comprehensive automated test suite for the Alloy stdio JSON-RPC 2.0 MCP server."""

from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest

from codex_mlx import mcp_server, studio

ROOT = Path(__file__).resolve().parents[1]


class _MockOMLXHandler(http.server.BaseHTTPRequestHandler):
    """Lightweight local HTTP double simulating oMLX endpoints for deterministic MCP tests."""

    state: dict = {}

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        return

    def _send_json(self, code: int, payload: dict) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/health":
            self._send_json(200, {"status": "ok", "pid": os.getpid()})
        elif self.path == "/admin/api/stats":
            self._send_json(200, {"uptime_seconds": 42, "loaded_models": 1})
        elif self.path == "/admin/api/models":
            self._send_json(200, {"models": self.state["models"]})
        elif self.path == "/v1/models/status":
            self._send_json(200, {"final_ceiling": 51_539_607_552, "models": self.state["models"]})
        elif self.path.startswith("/admin/api/hf/search"):
            self._send_json(200, {
                "models": [
                    {"repo_id": "mlx-community/Qwen4-35B-A3B-oQ6e-mtp", "size": 48_000_000_000, "downloads": 19000},
                    {"repo_id": "mlx-community/Huge-405B-8bit", "size": 420_000_000_000, "downloads": 1000},
                ]
            })
        else:
            self._send_json(404, {"error": f"unhandled GET {self.path}"})

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8") or "{}") if length else {}
        if self.path == "/admin/api/models/qwen4-35b-oq6e-mtp/load":
            self.state["models"][0]["loaded"] = True
            self._send_json(200, {"status": "loaded", "model": "qwen4-35b-oq6e-mtp"})
        elif self.path == "/admin/api/models/qwen4-35b-oq6e-mtp/unload":
            self.state["models"][0]["loaded"] = False
            self._send_json(200, {"status": "unloaded", "model": "qwen4-35b-oq6e-mtp"})
        elif self.path == "/admin/api/hf/download":
            self._send_json(200, {"task_id": "dl-1", "repo_id": body.get("repo_id"), "status": "queued"})
        elif self.path == "/v1/chat/completions":
            self._send_json(200, {
                "id": "chatcmpl-test",
                "model": body.get("model"),
                "choices": [{"index": 0, "message": {"role": "assistant", "content": "OK"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 1024 if body.get("stream") else 12, "completion_tokens": 64 if body.get("stream") else 2, "total_tokens": 1088 if body.get("stream") else 14},
            })
        else:
            self._send_json(404, {"error": f"unhandled POST {self.path}"})

    def do_PUT(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8") or "{}") if length else {}
        if self.path.endswith("/settings"):
            slug = self.path.split("/admin/api/models/")[1].split("/settings")[0]
            for m in self.state["models"]:
                if m["id"] == slug:
                    m.setdefault("settings", {}).update(body)
                    if "is_default" in body:
                        m["is_default"] = bool(body["is_default"])
                    self._send_json(200, {"status": "updated", "model": slug, "settings": body})
                    return
        self._send_json(404, {"error": f"unhandled PUT {self.path}"})


class AlloyMCPStdioTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _MockOMLXHandler.state = {
            "models": [
                {
                    "id": "qwen4-35b-oq6e-mtp",
                    "loaded": False,
                    "is_default": True,
                    "estimated_size": 51_152_978_794,
                    "qwen4_ple_ssd_offload_supported": True,
                    "qwen4_ple_resident_bytes": 51_152_978_794,
                    "qwen4_ple_mmap_bytes": 32_340_000_000,
                    "dflash_compatible": True,
                    "a8_prefill_supported": True,
                    "settings": {},
                },
                {
                    "id": "custom-org/mystery-7b-4bit",
                    "loaded": False,
                    "is_default": False,
                    "estimated_size": 4_200_000_000,
                    "settings": {},
                },
            ]
        }
        cls.httpd = socketserver.TCPServer(("127.0.0.1", 0), _MockOMLXHandler)
        cls.port = cls.httpd.server_address[1]
        cls.base_url = f"http://127.0.0.1:{cls.port}"
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def _rpc_session(self, messages: list[dict | str], base_url: str | None = None) -> tuple[int, dict[int, dict]]:
        env = os.environ.copy()
        env["OMLX_BASE_URL"] = base_url or self.base_url
        env["PYTHONPATH"] = str(ROOT)
        lines = [m if isinstance(m, str) else json.dumps(m) for m in messages]
        proc = subprocess.run(
            [sys.executable, "-m", "codex_mlx.mcp_server"],
            input="\n".join(lines) + "\n",
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
            check=False,
        )
        out: dict[int, dict] = {}
        for line in proc.stdout.splitlines():
            line = line.strip()
            if line.startswith("{"):
                obj = json.loads(line)
                if "id" in obj and obj["id"] is not None:
                    out[obj["id"]] = obj
        return proc.returncode, out

    def test_mcp_initialize_tools_and_all_thirteen_tools_roundtrip(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pi_dir = root / "pi-agent"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {"omlx": {"baseUrl": self.base_url + "/v1", "models": [{"id": "user-custom"}]}}
            }))
            env_patch = {
                "OMLX_MODEL_DIR": str(root / "empty-models"),
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "CODEX_HOME": str(root / "codex"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            old_env = {k: os.environ.get(k) for k in env_patch}
            os.environ.update(env_patch)
            try:
                code, res = self._rpc_session([
                    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
                    {"jsonrpc": "2.0", "method": "notifications/initialized"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
                    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "alloy_status", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "alloy_list_models", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "alloy_load_model", "arguments": {"model_id": "qwen4-35b-oq6e-mtp"}}},
                    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "alloy_quick_test", "arguments": {"model_id": "qwen4-35b-oq6e-mtp", "prompt": "Say OK"}}},
                    {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "alloy_set_default_model", "arguments": {"model_id": "qwen4-35b-oq6e-mtp"}}},
                    {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "alloy_apply_suggested_specs", "arguments": {"model_id": "qwen4-35b-oq6e-mtp", "reload": False}}},
                    {"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "alloy_apply_suggested_specs", "arguments": {"model_id": "custom-org/mystery-7b-4bit"}}},
                    {"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "alloy_search_hf_models", "arguments": {"query": "Qwen4", "fit_my_mac": True}}},
                    {"jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": {"name": "alloy_download_hf_model", "arguments": {"repo_id": "mlx-community/Qwen4-35B-A3B-oQ6e-mtp"}}},
                    {"jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": {"name": "alloy_get_model_settings", "arguments": {"model_id": "qwen4-35b-oq6e-mtp"}}},
                    {"jsonrpc": "2.0", "id": 13, "method": "tools/call", "params": {"name": "alloy_update_model_settings", "arguments": {"model_id": "qwen4-35b-oq6e-mtp", "settings": {"temperature": 0.85, "dflash_block_size": 6}, "reload": True}}},
                    {"jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": {"name": "alloy_speed_check", "arguments": {"model_id": "qwen4-35b-oq6e-mtp", "prompt_tokens": 1024, "max_tokens": 64}}},
                    {"jsonrpc": "2.0", "id": 15, "method": "tools/call", "params": {"name": "alloy_sync_clients", "arguments": {"dry_run": False}}},
                    {"jsonrpc": "2.0", "id": 16, "method": "tools/call", "params": {"name": "alloy_unload_model", "arguments": {"model_id": "qwen4-35b-oq6e-mtp"}}},
                ])
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

            self.assertEqual(code, 0)
            self.assertIn("serverInfo", res[1]["result"])
            tool_names = {t["name"] for t in res[2]["result"]["tools"]}
            self.assertEqual(tool_names, studio.EXPECTED_MCP_TOOLS)
            self.assertEqual(len(tool_names), 13)

            for req_id in range(3, 17):
                self.assertFalse(res[req_id]["result"].get("isError", False), f"Request {req_id} failed: {res[req_id]}")

            # Unrecognized model MUST return supported=False rather than guessing Qwen4 settings
            mystery = json.loads(res[9]["result"]["content"][0]["text"])
            self.assertFalse(mystery["supported"])

            # Hardware-fit search filters out 420 GB monster model
            search_res = json.loads(res[10]["result"]["content"][0]["text"])
            repo_ids = [m["repo_id"] for m in search_res["models"]]
            self.assertIn("mlx-community/Qwen4-35B-A3B-oQ6e-mtp", repo_ids)
            self.assertNotIn("mlx-community/Huge-405B-8bit", repo_ids)

            # Inspect + tune + speed-check + sync assertions
            got_settings = json.loads(res[12]["result"]["content"][0]["text"])
            self.assertTrue(got_settings["capabilities"]["dflash_compatible"])
            self.assertNotIn("trust_remote_code", got_settings["suggested_specs"])

            tuned = json.loads(res[13]["result"]["content"][0]["text"])
            self.assertEqual(tuned["updated"]["temperature"], 0.85)
            self.assertTrue(tuned["reloaded"])

            speed = json.loads(res[14]["result"]["content"][0]["text"])
            self.assertEqual(speed["prompt_tokens"], 1024)
            self.assertGreater(speed["decode_tps"], 0)

            synced = json.loads(res[15]["result"]["content"][0]["text"])
            self.assertEqual(synced["synced_clients"], ["pi"])
            pi_after = json.loads((pi_dir / "models.json").read_text())
            pi_ids = {m["id"] for m in pi_after["providers"]["omlx"]["models"]}
            self.assertIn("user-custom", pi_ids)
            self.assertIn("qwen4-35b-oq6e-mtp", pi_ids)
            self.assertIn("custom-org/mystery-7b-4bit", pi_ids)

    def test_mcp_error_handling_and_studio_verify_exit_codes(self) -> None:
        code, res = self._rpc_session([
            "not-valid-json",
            {"jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": {"name": "nonexistent_tool", "arguments": {}}},
        ])
        self.assertEqual(code, 0)
        self.assertTrue(res[20]["result"]["isError"])

        # Healthy backend passes verify_mcp
        ok_res = studio.verify_mcp(base_url=self.base_url)
        self.assertTrue(ok_res["ok"])
        self.assertEqual(ok_res["tool_count"], 13)

        # Refused backend MUST fail verify_mcp AND return non-zero CLI exit code
        bad_res = studio.verify_mcp(base_url="http://127.0.0.1:1")
        self.assertFalse(bad_res["ok"])
        self.assertIsNotNone(bad_res["error"])

        proc = subprocess.run(
            [sys.executable, "-m", "codex_mlx.studio", "verify-mcp", "--base-url", "http://127.0.0.1:1"],
            capture_output=True,
            text=True,
            env={**os.environ, "PYTHONPATH": str(ROOT)},
            timeout=15,
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)

    def test_speculative_guidance_returns_drafts_and_tuning_candidates(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            draft_dir = Path(tmp) / "qwen4-35b-dflash2"
            draft_dir.mkdir(parents=True)
            (draft_dir / "config.json").write_text("{}", encoding="utf-8")
            prev = os.environ.get("OMLX_DRAFT_DIR")
            os.environ["OMLX_DRAFT_DIR"] = tmp
            try:
                meta = {
                    "id": "qwen4-35b-oq6e-mtp",
                    "config_model_type": "qwen4_moe",
                    "dflash_compatible": True,
                    "dflash_compatibility_reason": "",
                    "mtp_compatible": True,
                    "mtp_compatibility_reason": "",
                    "settings": {
                        "qwen4_ple_ssd_offload": True,
                        "dflash_enabled": True,
                        "dflash_draft_quant_enabled": True,
                        "dflash_draft_quant_weight_bits": 4,
                        "dflash_verify_mode": "adaptive",
                        "dflash_block_size": 6,
                    },
                }
                guide = mcp_server._speculative_guidance("qwen4-35b-oq6e-mtp", meta, guard_gb=48.0)
                self.assertEqual(guide["active_summary"], "DFlash2 Q4 Adaptive b6")
                self.assertTrue(guide["known_draft"]["installed"])
                self.assertGreaterEqual(len(guide["tuning_candidates"]), 4)
                first = guide["tuning_candidates"][0]["settings"]
                self.assertEqual(first["dflash_block_size"], 6)
                self.assertEqual(first["dflash_verify_mode"], "adaptive")
            finally:
                if prev is None:
                    os.environ.pop("OMLX_DRAFT_DIR", None)
                else:
                    os.environ["OMLX_DRAFT_DIR"] = prev


if __name__ == "__main__":
    unittest.main()
