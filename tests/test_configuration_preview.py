import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from alloy import studio


class ConfigurationPreviewTests(unittest.TestCase):
    def test_sync_rejects_stale_preview_before_writing_any_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            settings = root / "t3.json"
            original = '{"theme":"light"}\n'
            changed = '{"theme":"dark"}\n'
            settings.write_text(original)
            env = {
                "PI_CODING_AGENT_DIR": str(root / "pi"),
                "T3_SETTINGS_PATH": str(settings),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with patch.dict(os.environ, env), patch.object(
                studio, "discover_local_models", return_value={"source": "test", "models": []}
            ):
                options = {"clients": ["pi", "t3"]}
                preview = studio.sync_clients({}, dry_run=True, **options)
                expected_hash = preview["preview_hash"]
                self.assertRegex(expected_hash, r"^[0-9a-f]{64}$")
                self.assertEqual(preview, studio.sync_clients({}, dry_run=True, **options))

                settings.write_text(changed)
                with self.assertRaisesRegex(studio.ConfigurationPreviewChanged, "changed since preview"):
                    studio.sync_clients({}, expected_hash=expected_hash, **options)
                self.assertEqual(settings.read_text(), changed)
                self.assertEqual(list(root.iterdir()), [settings])

                settings.write_text(original)
                applied = studio.sync_clients({}, expected_hash=expected_hash, **options)
                self.assertEqual(applied["preview_hash"], expected_hash)
                for write in preview["writes"]:
                    self.assertEqual(Path(write["path"]).read_text(), write["after"])

    def test_configure_rejects_a_changed_catalog_with_unchanged_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"CODEX_HOME": tmp}):
            manifest = {}
            options = {"client": "codex-profile", "model": "local"}
            discovery = {"models": [studio._model_entry_fallback("local", manifest)]}
            with patch.object(studio, "discover_local_models", return_value=discovery):
                preview = studio.configure_client(manifest, dry_run=True, **options)
                discovery["models"][0]["context_window"] *= 2
                with self.assertRaisesRegex(studio.ConfigurationPreviewChanged, "catalog changed since preview"):
                    studio.configure_client(manifest, expected_hash=preview["preview_hash"], **options)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_ensure_loopback_admin_auth_guards_non_loopback_and_existing_keys(self) -> None:
        from alloy import cli

        with tempfile.TemporaryDirectory() as tmp:
            settings_path = Path(tmp) / "settings.json"
            # Non-loopback or env API key must never modify settings.json
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "0.0.0.0", {}))
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {"OMLX_API_KEY": "secret"}))
            self.assertFalse(settings_path.exists())

            # Existing API key must stay untouched
            settings_path.write_text(json.dumps({"auth": {"api_key": "real-key", "skip_api_key_verification": False}}))
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))

            # Non-loopback server.host persisted in settings.json must never disable auth
            settings_path.write_text(
                json.dumps({"auth": {"api_key": None, "skip_api_key_verification": False}, "server": {"host": "0.0.0.0"}})
            )
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))

            # Unconfigured loopback settings.json enables skip_api_key_verification while preserving sibling keys
            settings_path.write_text(
                json.dumps({"auth": {"api_key": None, "skip_api_key_verification": False}, "server": {"port": 8000}})
            )
            self.assertTrue(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))
            updated = json.loads(settings_path.read_text(encoding="utf-8"))
            self.assertTrue(updated["auth"]["skip_api_key_verification"])
            self.assertEqual(updated["server"]["port"], 8000)
            # Second call is idempotent
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))

            # Subsequent non-loopback launch revokes the Alloy-managed bypass
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "0.0.0.0", {}))
            revoked = json.loads(settings_path.read_text(encoding="utf-8"))
            self.assertFalse(revoked["auth"]["skip_api_key_verification"])

            # Adding a persisted API key after Alloy enabled bypass also revokes it on next loopback launch
            self.assertTrue(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))
            settings_path.write_text(
                json.dumps({"auth": {"api_key": "added-later", "skip_api_key_verification": True}})
            )
            self.assertFalse(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}))
            revoked_keyed = json.loads(settings_path.read_text(encoding="utf-8"))
            self.assertFalse(revoked_keyed["auth"]["skip_api_key_verification"])
