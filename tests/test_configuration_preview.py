import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from alloy import cli, harnesses, omlx
from alloy.plan import ConfigurationPreviewChanged


class ConfigurationPreviewTests(unittest.TestCase):
    def test_sync_rejects_stale_preview_before_writing_any_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opencode = root / "opencode.json"
            original = '{"theme":"light"}\n'
            changed = '{"theme":"dark"}\n'
            opencode.write_text(original)
            env = {
                "PI_CODING_AGENT_DIR": str(root / "pi"),
                "OMLX_BASE_PATH": str(root / "omlx"),
                "OMLX_API_KEY": "",
                "OPENCODE_CONFIG_PATH": str(opencode),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            fake_disc = lambda *_a, **_kw: {"source": "test", "models": []}
            with patch.dict(os.environ, env):
                options = {"clients": ["pi", "opencode"], "discover_fn": fake_disc}
                preview = harnesses.sync_harnesses({}, dry_run=True, **options)
                expected_hash = preview["preview_hash"]
                self.assertRegex(expected_hash, r"^[0-9a-f]{64}$")
                self.assertEqual(preview, harnesses.sync_harnesses({}, dry_run=True, **options))

                opencode.write_text(changed)
                with self.assertRaisesRegex(ConfigurationPreviewChanged, "changed since preview"):
                    harnesses.sync_harnesses({}, expected_hash=expected_hash, **options)
                self.assertEqual(opencode.read_text(), changed)
                self.assertEqual(list(root.iterdir()), [opencode])

                opencode.write_text(original)
                applied = harnesses.sync_harnesses({}, expected_hash=expected_hash, **options)
                self.assertEqual(applied["preview_hash"], expected_hash)
                for write in preview["writes"]:
                    self.assertEqual(Path(write["path"]).read_text(), write["after"])

    def test_configure_rejects_a_changed_catalog_with_unchanged_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"CODEX_HOME": tmp}):
            manifest = {}
            discovery = {"source": "test", "models": [omlx.model_entry_fallback("local", manifest)]}
            options = {"client": "codex-profile", "model": "local", "discover_fn": lambda *_a, **_kw: discovery}
            preview = harnesses.configure_harness(manifest, dry_run=True, **options)
            discovery["models"][0]["context_window"] *= 2
            with self.assertRaisesRegex(ConfigurationPreviewChanged, "catalog changed since preview"):
                harnesses.configure_harness(manifest, expected_hash=preview["preview_hash"], **options)
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_provisions_one_random_private_key_for_concurrent_local_starts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            settings = root / "settings.json"
            settings.write_text(json.dumps({"server": {"port": 8000, "cors_origins": ["*"]}}))
            with ThreadPoolExecutor(max_workers=4) as pool:
                keys = list(pool.map(lambda host: cli._ensure_loopback_admin_auth(tmp, host, {}),
                                     ("localhost", "127.0.0.1", "::1", "localhost")))
            key = keys[0]
            self.assertRegex(key, r"^alloy_[A-Za-z0-9_-]{43}$")
            self.assertEqual(len(base64.urlsafe_b64decode(key.removeprefix("alloy_") + "=")), 32)
            self.assertEqual(keys, [key] * 4)
            self.assertEqual(settings.stat().st_mode & 0o777, 0o600)
            data = json.loads(settings.read_text())
            self.assertEqual(data["server"], {"port": 8000, "cors_origins": []})
            self.assertEqual(data["auth"], {
                "api_key": key, "skip_api_key_verification": False, "allow_unauthenticated_inference": False,
            })

            fresh = root / "fresh"
            self.assertNotEqual(cli._ensure_loopback_admin_auth(str(fresh), "localhost", {}), key)
            self.assertEqual(json.loads((fresh / "settings.json").read_text())["server"]["cors_origins"], [])

            custom = ["https://example.test"]
            data["server"]["cors_origins"] = custom
            settings.write_text(json.dumps(data))
            settings.chmod(0o644)
            self.assertEqual(cli._ensure_loopback_admin_auth(tmp, "localhost", {}), key)
            self.assertEqual(settings.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(settings.read_text())["server"]["cors_origins"], custom)

    def test_legacy_marker_is_revoked_for_every_auth_branch(self) -> None:
        cases = (
            ("localhost", {}, {}, {}, True),
            ("0.0.0.0", {}, {}, {}, False),
            ("localhost", {"OMLX_API_KEY": "explicit"}, {}, {}, False),
            ("localhost", {}, {}, {"host": "0.0.0.0"}, False),
            ("localhost", {}, {"api_key": "user-key"}, {}, False),
            ("localhost", {}, {"sub_keys": [{"key": "other"}]}, {}, False),
        )
        for host, env, auth, server, provisions in cases:
            with self.subTest(host=host, env=env, auth=auth, server=server), tempfile.TemporaryDirectory() as tmp:
                settings = Path(tmp) / "settings.json"
                marker = Path(tmp) / ".alloy-auto-loopback-auth"
                auth = {"skip_api_key_verification": True} | auth
                settings.write_text(json.dumps({"auth": auth, "server": server}))
                marker.touch()
                key = cli._ensure_loopback_admin_auth(tmp, host, env)
                self.assertEqual(key is not None, provisions)
                self.assertFalse(marker.exists())
                data = json.loads(settings.read_text())
                self.assertIs(data["auth"]["skip_api_key_verification"], False)
                if provisions:
                    self.assertEqual(data["auth"]["api_key"], key)
                    self.assertEqual(data["server"]["cors_origins"], [])
                else:
                    self.assertEqual(data["auth"], auth | {"skip_api_key_verification": False})

    def test_existing_managed_key_hardens_without_legacy_marker(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            settings = Path(tmp) / "settings.json"
            settings.write_text(json.dumps({
                "auth": {"api_key": "alloy_existing", "skip_api_key_verification": True},
                "server": {"cors_origins": ["*"]},
            }))
            self.assertEqual(cli._ensure_loopback_admin_auth(tmp, "127.0.0.1", {}), "alloy_existing")
            data = json.loads(settings.read_text())
            self.assertIs(data["auth"]["skip_api_key_verification"], False)
            self.assertEqual(data["server"]["cors_origins"], [])

    def test_resolve_local_api_key_honors_env_and_loopback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "settings.json").write_text(json.dumps({"auth": {"api_key": "alloy_test"}}))
            env = {"OMLX_BASE_PATH": tmp}
            for url in ("http://127.0.0.1:8000", "http://localhost/v1", "http://[::1]:8000"):
                self.assertEqual(cli.resolve_local_api_key(url, env=env), "alloy_test")
            for url in ("https://example.invalid", "http://localhost@example.invalid", "http://[bad", "localhost"):
                self.assertIsNone(cli.resolve_local_api_key(url, base_path=tmp, env={}))
            self.assertEqual(cli.resolve_local_api_key("http://localhost", base_path=tmp, env={}), "alloy_test")
            self.assertEqual(cli.resolve_local_api_key("http://localhost", env=env | {"OMLX_API_KEY": "override"}), "override")
            self.assertEqual(cli.resolve_local_api_key("https://example.invalid", env={"OMLX_API_KEY": "explicit"}), "explicit")
