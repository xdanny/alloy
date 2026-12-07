import io
import json
import os
from contextlib import redirect_stdout
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch
from urllib.error import URLError

from alloy import studio


class ClientUpdateTests(unittest.TestCase):
    def test_parse_semver(self) -> None:
        for raw, expected in (
            ("1.8.0", "1.8.0"),
            ("codex-cli 0.174.0", "0.174.0"),
            ("2.1.329 (Claude Code)", "2.1.329"),
            ("t3 v0.1.15-nightly.20261206.5812", "0.1.15-nightly.20261206.5812"),
            ("v1.2.3-beta.1+abc123", "1.2.3-beta.1"),
            ("1.2.3.4", None),
            ("01.2.3", None),
            ("version unknown", None),
            (None, None),
        ):
            with self.subTest(raw=raw):
                self.assertEqual(studio._parse_semver(raw), expected)

    def test_compare_versions_ignores_prerelease_order(self) -> None:
        for installed, latest, newer in (
            ("codex-cli 0.9.9", "0.10.0", True),
            ("0.1.15-nightly", "0.1.15", False),
            ("0.1.15", "0.1.15-nightly", False),
            ("0.1.15-nightly", "0.1.16-beta", True),
            ("2.0.0", "1.99.99", False),
            (None, "1.0.0", False),
            ("1.0.0", "unknown", False),
        ):
            with self.subTest(installed=installed, latest=latest):
                self.assertIs(studio._compare_versions(installed, latest), newer)

    def test_update_command_follows_symlinks_and_prefers_npm_inside_brew(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            link = root / "cli"
            for client, location, command in (
                ("pi", "Cellar/pi/1/bin/pi", "brew upgrade pi"),
                ("pi", "bin/pi", "npm install -g @earendil-works/pi-coding-agent@latest"),
                ("codex", "Caskroom/codex/1/codex", "brew upgrade codex"),
                ("codex", "Cellar/node/1/lib/node_modules/codex/bin/codex", "npm install -g @openai/codex@latest"),
                ("opencode", "lib/node_modules/opencode-ai/bin/opencode", "npm install -g opencode-ai@latest"),
                ("opencode", "Cellar/opencode/1/bin/opencode", "brew upgrade opencode"),
                ("opencode", "bin/opencode", "opencode upgrade"),
                ("claude", "lib/node_modules/claude/bin/claude", "npm install -g @anthropic-ai/claude-code@latest"),
                ("claude", "Caskroom/claude/1/claude", "claude update"),
                ("t3", "bin/t3", None),
            ):
                with self.subTest(client=client, location=location):
                    link.symlink_to(root / location)
                    self.assertEqual(studio._update_command(client, str(link)), command)
                    link.unlink()

    def test_check_client_updates_only_requests_installed_registry_clients(self) -> None:
        versions = {
            "pi": "1.8.0",
            "codex": "codex-cli 0.174.0",
            "claude": "2.1.329 (Claude Code)",
            "t3": "t3 v0.1.15-nightly.20261206.5812",
        }
        registry_versions = {
            "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest": "1.8.0",
            "https://registry.npmjs.org/@openai/codex/latest": "0.175.0",
            "https://registry.npmjs.org/@anthropic-ai/claude-code/latest": "2.1.330",
        }

        def registry_response(request, *, timeout):
            self.assertEqual(request.get_header("Accept"), "application/json")
            self.assertEqual(timeout, 1.5)
            if request.full_url.endswith("/claude-code/latest"):
                raise URLError("offline")
            return io.BytesIO(json.dumps({"version": registry_versions[request.full_url]}).encode())

        with (
            patch.object(studio, "_find_binary", side_effect=lambda client: client if client in versions else None),
            patch.object(studio, "_binary_version", side_effect=versions.get),
            patch.object(studio, "urlopen", side_effect=registry_response) as urlopen,
            patch.object(studio.time, "time", return_value=1234.5),
        ):
            output = studio.check_client_updates(timeout=1.5)
        self.assertEqual(output["checked_at"], 1234)
        self.assertCountEqual([call.args[0].full_url for call in urlopen.call_args_list], registry_versions)
        updates = output["updates"]
        self.assertEqual(updates["codex"], {
            "id": "codex",
            "installed_version": "0.174.0",
            "latest_version": "0.175.0",
            "update_available": True,
            "update_command": "npm install -g @openai/codex@latest",
            "status": "update_available",
            "note": None,
        })
        self.assertEqual(updates["pi"]["status"], "up_to_date")
        self.assertFalse(updates["pi"]["update_available"])
        self.assertEqual(updates["claude"]["status"], "unavailable")
        self.assertFalse(updates["claude"]["update_available"])
        self.assertIsNone(updates["claude"]["latest_version"])
        self.assertEqual(updates["opencode"]["status"], "not_installed")
        self.assertIsNone(updates["opencode"]["installed_version"])
        self.assertEqual(updates["t3"]["status"], "app_managed")
        self.assertEqual(updates["t3"]["note"], "Updates via T3 Code app")
        self.assertIsNone(updates["t3"]["update_command"])

    def test_check_client_updates_handles_timeouts_and_bad_payloads(self) -> None:
        for response in (TimeoutError(), io.BytesIO(b"invalid JSON"), io.BytesIO(b"[]"), io.BytesIO(b'{"version":42}')):
            with (
                self.subTest(response=response),
                patch.object(studio, "_find_binary", return_value="pi") as find_binary,
                patch.object(studio, "_binary_version", return_value="1.8.0"),
                patch.object(studio, "urlopen", side_effect=[response]),
            ):
                result = studio.check_client_updates(clients=["pi"])["updates"]
                find_binary.assert_called_once_with("pi")
                self.assertEqual(list(result), ["pi"])
                self.assertEqual(result["pi"]["status"], "unavailable")
                self.assertFalse(result["pi"]["update_available"])
                self.assertIsNone(result["pi"]["latest_version"])

    def test_check_updates_cli_passes_selection_and_timeout(self) -> None:
        output = io.StringIO()
        expected = {"updates": {}, "checked_at": 1234}
        with patch.object(studio, "check_client_updates", return_value=expected) as check, redirect_stdout(output):
            self.assertEqual(studio.main(["check-updates", "--clients", "t3", "pi", "--timeout", "1.5", "--json"]), 0)
        check.assert_called_once_with(clients=["t3", "pi"], timeout=1.5)
        self.assertEqual(json.loads(output.getvalue())["data"], expected)


class SelectiveOnboardingTests(unittest.TestCase):
    def setUp(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.pi_dir = root / "pi"
        self.codex_dir = root / "codex"
        self.opencode_path = root / "opencode.json"
        self.t3_path = root / "t3.json"
        self.state_path = root / "sync-state.json"
        self.preferred = studio.ALIASES["qwen4-5bit"]
        self.model_ids = ["first-local", self.preferred]
        self.enterContext(patch.dict(os.environ, {
            "PI_CODING_AGENT_DIR": str(self.pi_dir),
            "CODEX_HOME": str(self.codex_dir),
            "OPENCODE_CONFIG_PATH": str(self.opencode_path),
            "T3_SETTINGS_PATH": str(self.t3_path),
            "ALLOY_SYNC_STATE_PATH": str(self.state_path),
        }))
        self.enterContext(patch.object(studio, "discover_local_models", return_value={
            "source": "test",
            "models": [studio._model_entry_fallback(model, {}) for model in self.model_ids],
        }))

    def test_onboard_only_opencode(self) -> None:
        result = studio.sync_clients({}, clients=["opencode"], preferred_model=self.preferred)
        self.assertEqual(result["synced_clients"], ["opencode"])
        self.assertEqual([write["path"] for write in result["writes"]], [str(self.opencode_path)])
        config = json.loads(self.opencode_path.read_text())
        self.assertEqual(list(config["provider"]["omlx"]["models"]), self.model_ids)
        self.assertNotIn("model", config)
        for path in (self.pi_dir, self.codex_dir, self.t3_path):
            self.assertFalse(path.exists())

    def test_onboard_pi_and_t3_with_preferred_model(self) -> None:
        result = studio.sync_clients({}, clients=["pi", "t3"], preferred_model=self.preferred)
        self.assertEqual(result["synced_clients"], ["pi", "t3"])
        self.assertEqual(json.loads((self.pi_dir / "settings.json").read_text())["defaultModel"], self.preferred)
        self.assertTrue(json.loads(self.t3_path.read_text())["providerInstances"]["pi"]["enabled"])
        self.assertFalse(self.opencode_path.exists())
        self.assertFalse(self.codex_dir.exists())

    def test_preferred_model_preserves_existing_defaults(self) -> None:
        self.pi_dir.mkdir()
        self.codex_dir.mkdir()
        settings = self.pi_dir / "settings.json"
        profile = self.codex_dir / "omlx.config.toml"
        pi_default = {"defaultProvider": "omlx", "defaultModel": "first-local", "defaultThinkingLevel": "low"}
        settings.write_text(json.dumps(pi_default))
        profile.write_text('"model" = """\nfirst-local"""\nmodel_reasoning_effort = \'low\'\n[custom]\nmodel = \'other\'\n')

        result = studio.sync_clients({}, clients=["pi", "codex-profile"], preferred_model=self.preferred)

        self.assertEqual(result["synced_clients"], ["pi", "codex-profile"])
        self.assertEqual(json.loads(settings.read_text()), pi_default)
        codex = tomllib.loads(profile.read_text())
        self.assertEqual(codex["model"], "first-local")
        self.assertEqual(codex["model_reasoning_effort"], "low")
        self.assertEqual(codex["custom"]["model"], "other")

    def test_sync_cli_resolves_alias_for_new_codex_profile(self) -> None:
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(studio.main(["sync", "--clients", "codex", "--model", "qwen4-5bit", "--json"]), 0)
        profile = tomllib.loads((self.codex_dir / "omlx.config.toml").read_text())
        self.assertEqual(profile["model"], self.preferred)
        self.assertEqual(json.loads(output.getvalue())["data"]["synced_clients"], ["codex-profile"])

    def test_missing_preferred_model_is_ignored(self) -> None:
        result = studio.sync_clients({}, clients=["pi", "codex"], preferred_model="absent")
        for write in result["writes"]:
            self.assertNotIn("absent", write["after"])
        self.assertEqual(json.loads((self.pi_dir / "settings.json").read_text())["defaultModel"], "first-local")
        profile = tomllib.loads((self.codex_dir / "omlx.config.toml").read_text())
        self.assertEqual(profile["model"], "first-local")

    def test_omitted_selection_syncs_configured_clients_but_empty_selection_skips_them(self) -> None:
        studio.sync_clients({}, clients=["opencode"])
        self.assertEqual(studio.sync_clients({}, dry_run=True)["synced_clients"], ["opencode"])
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(studio.main(["sync", "--clients", "--dry-run", "--json"]), 0)
        data = json.loads(output.getvalue())["data"]
        self.assertEqual(data["synced_clients"], [])
        self.assertEqual(data["writes"], [])
