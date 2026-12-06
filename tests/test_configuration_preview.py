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
