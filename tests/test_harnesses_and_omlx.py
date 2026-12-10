"""Tests for the Harness adapter seam and upstream oMLX.app interop."""

from __future__ import annotations

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from alloy import cli, harnesses, omlx

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / "locks/manifest.json").read_text())


class OMLXAppInteropTests(unittest.TestCase):
    def test_base_path_respects_env_then_omlx_app_bootstrap_then_default(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bootstrap = root / "base-path"
            custom = root / "custom-omlx"
            bootstrap.write_text(f"{custom}\n", encoding="utf-8")

            with patch.object(omlx, "OMLX_APP_BOOTSTRAP_FILE", bootstrap):
                self.assertEqual(omlx.resolve_base_path({}), custom)
                self.assertEqual(omlx.resolve_base_path({"OMLX_BASE_PATH": str(root / "env-omlx")}), root / "env-omlx")
                bootstrap.unlink()
                self.assertEqual(omlx.resolve_base_path({}), Path("~/.omlx").expanduser())

    def test_base_url_and_model_dirs_follow_shared_omlx_settings(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            extra_models = root / "external-models"
            primary_models = root / "models"
            (primary_models / "qwen4-35b-oq6e-mtp").mkdir(parents=True)
            (primary_models / "qwen4-35b-oq6e-mtp" / "config.json").write_text(
                json.dumps({"model_type": "qwen4_moe", "max_position_embeddings": 1_048_576})
            )
            (extra_models / "llama-3.3-8b").mkdir(parents=True)
            (extra_models / "llama-3.3-8b" / "config.json").write_text(
                json.dumps({"model_type": "llama", "max_position_embeddings": 131_072})
            )
            (root / "settings.json").write_text(json.dumps({
                "server": {"host": "0.0.0.0", "port": 8111},
                "model": {"model_dirs": [str(primary_models), str(extra_models)]},
            }))

            env = {"OMLX_BASE_PATH": str(root)}
            self.assertEqual(omlx.resolve_base_url(env=env), "http://127.0.0.1:8111")
            self.assertEqual(omlx.resolve_base_url(env=env | {"OMLX_PORT": "9000"}), "http://127.0.0.1:9000")
            self.assertEqual(omlx.resolve_base_url(env=env | {"OMLX_BASE_URL": "http://127.0.0.1:9999/v1"}), "http://127.0.0.1:9999")
            self.assertEqual(omlx.resolve_model_dirs(env=env), [primary_models, extra_models])

            discovered = omlx.discover_models_from_disk(omlx.resolve_model_dirs(env=env), base_path=root)
            self.assertEqual([m["id"] for m in discovered], ["qwen4-35b-oq6e-mtp", "llama-3.3-8b"])

    def test_find_app_and_shim_binary_discovery(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "oMLX.app"
            plist = app / "Contents" / "Info.plist"
            plist.parent.mkdir(parents=True)
            with plist.open("wb") as handle:
                plistlib.dump({"CFBundleIdentifier": "app.omlx", "CFBundleShortVersionString": "0.8.6"}, handle)

            found = omlx.find_app(roots=(root,))
            self.assertIsNotNone(found)
            assert found is not None
            self.assertEqual(found.path, app)
            self.assertEqual(found.version, "0.8.6")

            shim = root / "base" / "bin" / "omlx"
            shim.parent.mkdir(parents=True)
            shim.write_text("#!/bin/sh\n")
            shim.chmod(0o755)
            fake_manifest = {"runtime": {"venv": str(root / "missing-venv")}}
            self.assertEqual(omlx.find_binary(fake_manifest, base_path=root / "base", env={}), str(shim))

    def test_download_passes_resolved_omlx_base_model_and_draft_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bootstrap = root / "base-path"
            custom_base = root / "omlx-custom"
            custom_models = root / "external-models"
            custom_base.mkdir()
            bootstrap.write_text(f"{custom_base}\n", encoding="utf-8")
            (custom_base / "settings.json").write_text(json.dumps({
                "model": {"model_dirs": [str(custom_models), str(custom_base / "models")]},
            }))

            clean_env = {
                k: v for k, v in os.environ.items()
                if k not in ("OMLX_BASE_PATH", "OMLX_MODEL_DIR", "OMLX_DRAFT_DIR")
            }
            with (
                patch.dict(os.environ, clean_env, clear=True),
                patch.object(omlx, "OMLX_APP_BOOTSTRAP_FILE", bootstrap),
                patch.object(cli, "_exec_script") as exec_script,
            ):
                cli.main(["download", "--model", "qwen4-6bit"])

            exec_script.assert_called_once()
            args, kwargs = exec_script.call_args
            self.assertEqual(args, ("download.sh", "qwen4-35b-oq6e-mtp"))
            self.assertEqual(kwargs["OMLX_BASE_PATH"], str(custom_base))
            self.assertEqual(kwargs["OMLX_MODEL_DIR"], str(custom_models))
            self.assertEqual(kwargs["OMLX_DRAFT_DIR"], str(custom_base / "drafts"))


class HarnessSeamAndZero401Tests(unittest.TestCase):
    def test_reconcile_loopback_auth_only_updates_matching_endpoint_harnesses(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / "omlx"
            base.mkdir()
            (base / "settings.json").write_text(json.dumps({"auth": {"api_key": "alloy_fresh_key"}}))

            pi_dir = root / "pi"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "http://127.0.0.1:8000/v1",
                        "apiKey": "omlx-local",
                        "models": [{"id": "qwen4-35b-oq6e-mtp"}],
                    }
                }
            }))
            oc_path = root / "opencode.json"
            oc_path.write_text(json.dumps({
                "provider": {
                    "omlx": {
                        "options": {"baseURL": "http://127.0.0.1:8999/v1", "apiKey": "other-port-key"},
                        "models": {"qwen4-35b-oq6e-mtp": {"limit": {"context": 1048576}}},
                    }
                }
            }))

            env = {
                "OMLX_BASE_PATH": str(base),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            discovery = {"source": "test", "models": [omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", MANIFEST)]}
            with patch.dict(os.environ, env, clear=False):
                synced = harnesses.reconcile_loopback_auth(
                    MANIFEST, "http://127.0.0.1:8000", discover_fn=lambda *a, **kw: discovery,
                )
                self.assertEqual(synced, ["pi"])
                self.assertEqual(
                    json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"],
                    "alloy_fresh_key",
                )
                # OpenCode pointed at port 8999 must remain untouched
                self.assertEqual(
                    json.loads(oc_path.read_text())["provider"]["omlx"]["options"]["apiKey"],
                    "other-port-key",
                )
                # Re-running is a no-op once synced
                self.assertEqual(
                    harnesses.reconcile_loopback_auth(
                        MANIFEST, "http://127.0.0.1:8000", discover_fn=lambda *a, **kw: discovery,
                    ),
                    [],
                )

    def test_serve_detects_running_omlx_and_heals_drifted_keys(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / "omlx"
            base.mkdir()
            (base / "settings.json").write_text(json.dumps({
                "server": {"host": "127.0.0.1", "port": 8000},
                "auth": {"api_key": "alloy_live_key"},
            }))
            pi_dir = root / "pi"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {"omlx": {"baseUrl": "http://127.0.0.1:8000/v1", "apiKey": "omlx-local", "models": []}}
            }))
            env = {
                "OMLX_BASE_PATH": str(base),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            health = {"status": "healthy", "pid": 4242, "engine_pool": {"loaded_count": 1, "model_count": 3}}
            discovery = {"source": "live", "models": [omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", MANIFEST)]}
            out = io.StringIO()
            with (
                patch.dict(os.environ, env, clear=False),
                patch.object(cli.socket, "create_connection", return_value=MagicMock()),
                patch.object(omlx, "probe_health", return_value=health),
                patch.object(omlx, "discover_models", return_value=discovery),
                redirect_stdout(out),
            ):
                rc = cli.main(["serve"])
            self.assertEqual(rc, 0)
            self.assertIn("oMLX is already running at http://127.0.0.1:8000 (PID 4242, 1/3 models loaded)", out.getvalue())
            self.assertIn("Synced oMLX API key to: pi", out.getvalue())
            self.assertEqual(
                json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"],
                "alloy_live_key",
            )


if __name__ == "__main__":
    unittest.main()
