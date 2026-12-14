"""Tests for alloy/models.py (live oMLX model control, speculative guidance, speed checks, HF search, quick tests)."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

from alloy import models


class _MockOMLXHandler(BaseHTTPRequestHandler):
    state: dict = {}

    def log_message(self, format: str, *args: object) -> None:
        return

    def _send_json(self, code: int, obj: object) -> None:
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send_json(200, {"status": "healthy", "engine_pool": {"final_ceiling": 48 * 1024**3}})
            return
        if self.path == "/v1/models/status":
            self._send_json(200, {"final_ceiling": 48 * 1024**3})
            return
        if self.path == "/admin/api/models":
            self._send_json(200, {"models": list(self.state["models"].values())})
            return
        if self.path.startswith("/admin/api/hf/search"):
            self._send_json(200, {"models": [
                {"id": "mlx-community/Qwen4-35B-A3B-oQ6e-mtp", "size": 45 * 1024**3},
                {"id": "mlx-community/Too-Huge-405B", "size": 250 * 1024**3},
            ]})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        body = json.loads(raw.decode("utf-8")) if raw else {}

        if self.path.endswith("/load"):
            mid = self.path.split("/")[4]
            self.state["models"][mid]["loaded"] = True
            self._send_json(200, {"loaded": True, "id": mid})
            return
        if self.path.endswith("/unload"):
            mid = self.path.split("/")[4]
            self.state["models"][mid]["loaded"] = False
            self._send_json(200, {"unloaded": True, "id": mid})
            return
        if self.path == "/v1/chat/completions":
            if body.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                chunks = [
                    {"choices": [{"delta": {"content": "1. Use MLX"}, "finish_reason": None}]},
                    {"choices": [{"delta": {"content": " cache."}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 120, "completion_tokens": 18}},
                ]
                for c in chunks:
                    self.wfile.write(f"data: {json.dumps(c)}\n\n".encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
                return
            self._send_json(200, {
                "choices": [{"message": {"content": "hello from mock", "reasoning_content": "thought"}}],
                "usage": {"prompt_tokens": 5, "completion_tokens": 3},
            })
            return
        self._send_json(404, {"error": "not found"})

    def do_PUT(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        if self.path.endswith("/settings"):
            mid = self.path.split("/")[4]
            self.state["models"][mid].setdefault("settings", {}).update(body)
            self._send_json(200, {"ok": True, "settings": self.state["models"][mid]["settings"]})
            return
        self._send_json(404, {"error": "not found"})


class ModelOpsTests(unittest.TestCase):
    def setUp(self) -> None:
        _MockOMLXHandler.state = {
            "models": {
                "qwen4-35b-oq6e-mtp": {
                    "id": "qwen4-35b-oq6e-mtp",
                    "loaded": True,
                    "is_default": True,
                    "model_context_length": 1_048_576,
                    "dflash_compatible": True,
                    "mtp_compatible": True,
                    "settings": {"max_context_window": 1_048_576, "qwen4_ple_ssd_offload": True},
                },
            }
        }
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _MockOMLXHandler)
        self.base_url = f"http://127.0.0.1:{self.server.server_port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def test_load_unload_settings_tune_apply_specs_speed_search_and_quick_test(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            drafts = Path(tmp) / "drafts"
            (drafts / "qwen4-35b-dflash2").mkdir(parents=True)
            (drafts / "qwen4-35b-dflash2" / "config.json").write_text("{}")
            with patch.dict(os.environ, {"OMLX_DRAFT_DIR": str(drafts)}, clear=False):
                settings = models.get_model_settings("qwen4-35b-oq6e-mtp", base_url=self.base_url)
                self.assertTrue(settings["speculative"]["known_draft"]["installed"])
                self.assertTrue(settings["suggested_specs"]["dflash_enabled"])

                tuned = models.update_model_settings(
                    "qwen4-35b-oq6e-mtp", {"temperature": 0.9}, reload=True, base_url=self.base_url,
                )
                self.assertTrue(tuned["reloaded"])
                self.assertEqual(tuned["updated"], {"temperature": 0.9})

                applied = models.apply_suggested_specs("qwen4-35b-oq6e-mtp", reload=False, base_url=self.base_url)
                self.assertTrue(applied["supported"])
                self.assertTrue(applied["applied"]["dflash_enabled"])

                unknown = models.apply_suggested_specs("mystery-7b", reload=False, base_url=self.base_url)
                self.assertFalse(unknown["supported"])

                speed = models.speed_check("qwen4-35b-oq6e-mtp", prompt_tokens=128, max_tokens=32, base_url=self.base_url)
                self.assertEqual(speed["prompt_tokens"], 120)
                self.assertEqual(speed["completion_tokens"], 18)
                self.assertGreater(speed["decode_tps"], 0)

                found = models.search_hf("qwen4", fit_my_mac=True, base_url=self.base_url)
                self.assertEqual([m["id"] for m in found["models"]], ["mlx-community/Qwen4-35B-A3B-oQ6e-mtp"])

                reply = models.quick_test("qwen4-35b-oq6e-mtp", "hi", base_url=self.base_url)
                self.assertEqual(reply["content"], "hello from mock")
                self.assertEqual(reply["reasoning"], "thought")

    def test_speculative_guidance_detects_matching_draft_and_candidates(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            drafts = Path(tmp)
            (drafts / "qwen4-35b-dflash2").mkdir()
            (drafts / "qwen4-35b-dflash2" / "config.json").write_text("{}")
            meta = {
                "config_model_type": "qwen4_moe",
                "dflash_compatible": True,
                "mtp_compatible": True,
                "settings": {"qwen4_ple_ssd_offload": True},
            }
            guide = models.speculative_guidance("qwen4-35b-oq6e-mtp", meta, guard_gb=48.0, drafts_dir=drafts)
            self.assertTrue(guide["known_draft"]["installed"])
            self.assertGreaterEqual(len(guide["tuning_candidates"]), 5)
            self.assertIsNone(guide["tuning_candidates"][0]["settings"]["dflash_block_size"])
            self.assertEqual(guide["tuning_candidates"][0]["settings"]["dflash_verify_mode"], "adaptive")
            self.assertEqual(guide["tuning_candidates"][1]["settings"]["dflash_block_size"], 6)

    def test_suggested_specs_for_inkling_and_qwen4_8bit_mxfp8(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            drafts = Path(tmp)
            ink = models.suggested_specs_for("inkling-2-mini-native", guard_gb=52.0, drafts_dir=drafts)
            self.assertIsNotNone(ink)
            assert ink is not None
            self.assertEqual(ink["thinking_budget_tokens"], 6144)
            self.assertEqual(ink["top_p"], 1.0)
            self.assertEqual(ink["top_k"], 0)

            for slug in ("qwen4-35b-oq8e-mtp", "qwen4-35b-mxfp8"):
                q = models.suggested_specs_for(slug, guard_gb=52.0, drafts_dir=drafts)
                self.assertIsNotNone(q)
                assert q is not None
                self.assertTrue(q["qwen4_ple_ssd_offload"])
                self.assertFalse(q["thinking_budget_enabled"])
                self.assertTrue(q["preserve_thinking"])


if __name__ == "__main__":
    unittest.main()
