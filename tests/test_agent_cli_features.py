"""Tests for lean 8-verb CLI surface and agent/user features (`init`, `doctor --json/--fix`, `run`, `skill`, `model`)."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from alloy import cli, diagnostics, omlx, onboarding, profiles, skill

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / "locks/manifest.json").read_text(encoding="utf-8"))


class HardwareRecommendationTests(unittest.TestCase):
    def test_ram_tier_recommendations(self) -> None:
        r64 = profiles.recommend_for_ram(64.0)
        self.assertEqual(r64["model_profile"], "64gb")
        self.assertEqual(r64["model"], "qwen4-35b-oq6e-mtp")

        r36 = profiles.recommend_for_ram(36.0)
        self.assertEqual(r36["model_profile"], "36gb")
        self.assertEqual(r36["model"], "qwen4-35b-oq5e-mtp")

        r24 = profiles.recommend_for_ram(24.0)
        self.assertEqual(r24["model_profile"], "36gb")
        self.assertEqual(r24["model"], "inkling-2-mini-oq4e-mtp")


class DoctorJsonAndAutoFixTests(unittest.TestCase):
    def test_doctor_json_and_fix_heals_missing_key_and_harness_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            pi_dir = root / "pi"
            pi_dir.mkdir()
            oc_path = root / "opencode.json"
            sync_state = root / "sync-state.json"

            # Seed Pi with a stale key so auth drift is triggered once key is provisioned.
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "http://127.0.0.1:8000/v1",
                        "apiKey": "stale-key",
                        "models": [{"id": "qwen4-35b-oq6e-mtp"}],
                    }
                }
            }))

            fake_disc = {
                "source": "live",
                "models": [
                    omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", manifest=MANIFEST) | {"loaded": True},
                ],
            }
            fake_bin = root / "omlx-bin"
            fake_bin.write_text("#!/bin/sh\n")
            fake_bin.chmod(0o755)
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_BIN": str(fake_bin),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "CODEX_CONFIG_PATH": str(root / "codex.toml"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "ALLOY_SYNC_STATE_PATH": str(sync_state),
            }
            with patch.dict(os.environ, env, clear=False):
                report = diagnostics.collect_report(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: f"/usr/bin/{cid}" if cid == "pi" else None,
                    version_reader=lambda _b: "1.9.0",
                    health_probe=lambda _u: {"status": "healthy", "pid": 1234},
                )
                codes = {i["code"] for i in report["issues"]}
                self.assertIn("missing_api_key", codes)

                # Dry-run fix should NOT write settings.json yet.
                dry = diagnostics.apply_fixes(
                    MANIFEST, report, base_url="http://127.0.0.1:8000", dry_run=True,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                )
                self.assertTrue(dry["dry_run"])
                self.assertIn("missing_api_key", dry["fixed_codes"])
                self.assertFalse((base_path / "settings.json").exists())

                # Real fix provisions key AND syncs Pi so it matches settings.json.
                applied = diagnostics.apply_fixes(
                    MANIFEST, report, base_url="http://127.0.0.1:8000", dry_run=False,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                )
                self.assertFalse(applied["dry_run"])
                self.assertGreaterEqual(applied["fixed_count"], 2)
                saved_key = json.loads((base_path / "settings.json").read_text())["auth"]["api_key"]
                pi_key = json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"]
                self.assertEqual(pi_key, saved_key)

                after = diagnostics.collect_report(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: f"/usr/bin/{cid}" if cid == "pi" else None,
                    version_reader=lambda _b: "1.9.0",
                    health_probe=lambda _u: {"status": "healthy", "pid": 1234},
                )
                self.assertTrue(after["ok"])
                self.assertEqual([i for i in after["issues"] if i["severity"] in ("error", "warning")], [])

    def test_doctor_fix_does_not_rewrite_remote_or_other_port_harnesses(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            pi_dir = root / "pi"
            pi_dir.mkdir()
            oc_path = root / "opencode.json"

            # Pi points at a remote server; OpenCode points at local :8000
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "https://remote.example/v1",
                        "apiKey": "remote-secret",
                        "models": [{"id": "qwen4-35b-oq6e-mtp"}],
                    }
                }
            }))
            oc_path.write_text(json.dumps({
                "provider": {
                    "omlx": {
                        "options": {"baseURL": "http://127.0.0.1:8000/v1", "apiKey": "old-local"},
                        "models": {"qwen4-35b-oq6e-mtp": {"name": "qwen4-35b-oq6e-mtp"}},
                    }
                }
            }))
            fake_disc = {
                "source": "live",
                "models": [omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", manifest=MANIFEST) | {"loaded": True}],
            }
            fake_bin = root / "omlx-bin"
            fake_bin.write_text("#!/bin/sh\n")
            fake_bin.chmod(0o755)
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_BIN": str(fake_bin),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "CODEX_CONFIG_PATH": str(root / "codex.toml"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with patch.dict(os.environ, env, clear=False):
                report = diagnostics.collect_report(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda _cid: None,
                    health_probe=lambda _u: {"status": "healthy"},
                )
                # Remote Pi must not be flagged as local auth drift
                self.assertNotIn("pi", {i.get("client") for i in report["issues"] if i["code"] == "harness_auth_drift"})
                diagnostics.apply_fixes(
                    MANIFEST, report, base_url="http://127.0.0.1:8000", dry_run=False,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                )

            saved_key = json.loads((base_path / "settings.json").read_text())["auth"]["api_key"]
            pi_saved = json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]
            oc_saved = json.loads(oc_path.read_text())["provider"]["omlx"]["options"]
            # Remote Pi stays untouched; matching local OpenCode gets the provisioned key
            self.assertEqual(pi_saved["baseUrl"], "https://remote.example/v1")
            self.assertEqual(pi_saved["apiKey"], "remote-secret")
            self.assertEqual(oc_saved["apiKey"], saved_key)


class InitOnboardingTests(unittest.TestCase):
    def test_init_reuses_existing_omlx_and_syncs_detected_harnesses_and_skill(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            fake_bin = root / "omlx-bin"
            fake_bin.write_text("#!/bin/sh\n")
            fake_bin.chmod(0o755)
            pi_dir = root / "pi"
            oc_path = root / "opencode.json"
            codex_path = root / "codex.toml"
            skills_dir = root / "agents-skills"

            fake_disc = {
                "source": "disk",
                "models": [
                    omlx.model_entry_fallback("qwen4-35b-oq5e-mtp", manifest=MANIFEST) | {"loaded": False},
                ],
            }
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_BIN": str(fake_bin),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(oc_path),
                "CODEX_CONFIG_PATH": str(codex_path),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
                "ALLOY_AGENTS_SKILLS_DIR": str(skills_dir),
            }
            installed = {"pi": "/usr/bin/pi", "opencode": "/usr/bin/opencode", "claude": "/usr/bin/claude"}
            with patch.dict(os.environ, env, clear=False):
                # Dry-run writes nothing; skill install is on by default
                preview = onboarding.run_init(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    dry_run=True,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: installed.get(cid),
                    health_probe=lambda _u: None,
                    ram_gb=36.0,
                )
                self.assertEqual(preview["hardware"]["recommendation"]["model_profile"], "36gb")
                self.assertEqual(preview["omlx"]["runtime"]["status"], "reused")
                self.assertEqual(preview["download"]["status"], "reused_existing")
                self.assertEqual(set(preview["sync"]["synced_clients"]), {"pi", "opencode"})
                self.assertEqual(preview["skill"]["targets"], ["agents"])
                self.assertFalse((skills_dir / "alloy" / "SKILL.md").exists())

                # Real run writes auth, Pi, OpenCode, and SKILL.md
                applied = onboarding.run_init(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    dry_run=False,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: installed.get(cid),
                    health_probe=lambda _u: {"status": "healthy"},
                    ram_gb=36.0,
                )
                self.assertEqual(applied["omlx"]["auth"], "provisioned")
                self.assertTrue((pi_dir / "models.json").is_file())
                oc_cfg = json.loads(oc_path.read_text())
                self.assertIn("qwen4-35b-oq5e-mtp", oc_cfg["provider"]["omlx"]["models"])
                skill_file = skills_dir / "alloy" / "SKILL.md"
                self.assertTrue(skill_file.is_file())
                self.assertIn("name: alloy", skill_file.read_text())

    def test_init_expected_hash_works_across_auth_provisioning_and_aborts_cleanly_on_mismatch(self) -> None:
        from alloy.plan import ConfigurationPreviewChanged

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            fake_bin = root / "omlx-bin"
            fake_bin.write_text("#!/bin/sh\n")
            fake_bin.chmod(0o755)
            pi_dir = root / "pi"
            fake_disc = {
                "source": "disk",
                "models": [omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", manifest=MANIFEST)],
            }
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_BIN": str(fake_bin),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "OPENCODE_CONFIG_PATH": str(root / "opencode.json"),
                "CLAUDE_CONFIG_PATH": str(root / "claude.json"),
                "CODEX_CONFIG_PATH": str(root / "codex.toml"),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
                "ALLOY_AGENTS_SKILLS_DIR": str(root / "skills"),
            }
            with patch.dict(os.environ, env, clear=False):
                preview = onboarding.run_init(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    clients=["pi"],
                    download=False,
                    install_skill_flag=False,
                    dry_run=True,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: "/usr/bin/pi" if cid == "pi" else None,
                    health_probe=lambda _u: None,
                    ram_gb=64.0,
                )
                preview_hash = preview["sync"]["preview_hash"]

                with self.assertRaises(ConfigurationPreviewChanged):
                    onboarding.run_init(
                        MANIFEST,
                        base_url="http://127.0.0.1:8000",
                        clients=["pi"],
                        download=False,
                        install_skill_flag=False,
                        dry_run=False,
                        expected_hash="deadbeef",
                        discover_fn=lambda *_a, **_kw: fake_disc,
                        binary_finder=lambda cid: "/usr/bin/pi" if cid == "pi" else None,
                        health_probe=lambda _u: None,
                        ram_gb=64.0,
                    )
                self.assertFalse((base_path / "settings.json").exists())

                applied = onboarding.run_init(
                    MANIFEST,
                    base_url="http://127.0.0.1:8000",
                    clients=["pi"],
                    download=False,
                    install_skill_flag=False,
                    dry_run=False,
                    expected_hash=preview_hash,
                    discover_fn=lambda *_a, **_kw: fake_disc,
                    binary_finder=lambda cid: "/usr/bin/pi" if cid == "pi" else None,
                    health_probe=lambda _u: None,
                    ram_gb=64.0,
                )
                self.assertEqual(applied["omlx"]["auth"], "provisioned")
                saved_key = json.loads((base_path / "settings.json").read_text())["auth"]["api_key"]
                pi_key = json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["apiKey"]
                self.assertEqual(pi_key, saved_key)


class UniversalRunAndSkillCliTests(unittest.TestCase):
    def test_choose_default_model_prefers_loaded_then_recommended_then_first(self) -> None:
        loaded_disc = {
            "source": "live",
            "models": [
                {"id": "qwen4-35b-oq6e-mtp", "loaded": False},
                {"id": "inkling-2-mini-oq4e-mtp", "loaded": True},
            ],
        }
        self.assertEqual(
            onboarding.choose_default_model(MANIFEST, discovered=loaded_disc, ram_gb=64.0),
            "inkling-2-mini-oq4e-mtp",
        )
        unloaded_disc = {
            "source": "disk",
            "models": [
                {"id": "qwen4-35b-oq4e-mtp", "loaded": False},
                {"id": "qwen4-35b-oq5e-mtp", "loaded": False},
            ],
        }
        self.assertEqual(
            onboarding.choose_default_model(MANIFEST, discovered=unloaded_disc, ram_gb=36.0),
            "qwen4-35b-oq5e-mtp",
        )

    def test_run_json_and_print_work_across_all_four_harnesses_with_passthrough_args(self) -> None:
        fake_disc = {"source": "live", "models": [{"id": "qwen4-35b-oq6e-mtp", "loaded": True}]}
        with patch.object(omlx, "discover_models", return_value=fake_disc):
            for client in ("pi", "codex", "opencode", "claude"):
                with self.subTest(client=client):
                    buf = io.StringIO()
                    with contextlib.redirect_stdout(buf):
                        rc = cli.main(["run", client, "--model", "qwen4-6bit", "--json", "--", "-p", "hi", "--version"])
                    self.assertEqual(rc, 0)
                    data = json.loads(buf.getvalue())
                    self.assertEqual(data["client"], client)
                    self.assertEqual(data["model"], "qwen4-35b-oq6e-mtp")
                    self.assertIn("-p", data["argv"])
                    self.assertIn("hi", data["argv"])
                    self.assertIn("--version", data["argv"])

    def test_help_shows_only_the_eight_lean_top_level_commands(self) -> None:
        buf = io.StringIO()
        with self.assertRaises(SystemExit) as ctx, contextlib.redirect_stdout(buf):
            cli.main(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        help_text = buf.getvalue()
        for visible in ("init", "serve", "doctor", "sync", "run", "model", "skill", "bench"):
            self.assertIn(f"    {visible} ", help_text)
        for removed in ("studio", "mcp", "speed-check", "setup", "download", "configure"):
            self.assertNotIn(f"    {removed} ", help_text)

    def test_skill_print_and_install_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            skills_dir = Path(tmp) / "skills"
            with patch.dict(os.environ, {"ALLOY_AGENTS_SKILLS_DIR": str(skills_dir)}, clear=False):
                out_print = io.StringIO()
                with contextlib.redirect_stdout(out_print):
                    self.assertEqual(cli.main(["skill", "print"]), 0)
                self.assertIn("alloy doctor --json", out_print.getvalue())

                out_install = io.StringIO()
                with contextlib.redirect_stdout(out_install):
                    self.assertEqual(cli.main(["skill", "install", "--target", "agents", "--json"]), 0)
                payload = json.loads(out_install.getvalue())
                self.assertEqual(payload["targets"], ["agents"])
                self.assertTrue((skills_dir / "alloy" / "SKILL.md").is_file())

    def test_skill_install_all_reaches_first_time_harness_roots(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pi_root = root / "pi-agent"
            claude_root = root / "claude"
            codex_root = root / "codex"
            # Harness roots exist, but none have a pre-existing skills/ subdirectory yet
            pi_root.mkdir()
            claude_root.mkdir()
            codex_root.mkdir()
            env = {
                "ALLOY_AGENTS_SKILLS_DIR": str(root / "agents" / "skills"),
                "PI_CODING_AGENT_DIR": str(pi_root),
                "CLAUDE_SKILLS_DIR": str(claude_root / "skills"),
                "CODEX_HOME": str(codex_root),
            }
            with patch.dict(os.environ, env, clear=False):
                res = skill.install_skill(targets=["all"], dry_run=False)
            self.assertEqual(res["targets"], ["agents", "pi", "claude", "codex"])
            self.assertTrue((pi_root / "skills" / "alloy" / "SKILL.md").is_file())
            self.assertTrue((claude_root / "skills" / "alloy" / "SKILL.md").is_file())
            self.assertTrue((codex_root / "skills" / "alloy" / "SKILL.md").is_file())

    def test_model_pull_defaults_to_ram_recommendation(self) -> None:
        with (
            patch.object(omlx, "compute_hardware_serve_defaults", return_value={"physical_gb": 36.0}),
            patch.object(omlx, "download_models", return_value=[]) as dl,
        ):
            self.assertEqual(cli.main(["model", "pull"]), 0)
            self.assertEqual(dl.call_args.kwargs["slugs"], ["qwen4-35b-oq5e-mtp"])

    def test_run_syncs_requested_base_url_for_pi_and_opencode_before_exec(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            pi_dir = root / "pi"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "http://127.0.0.1:8000/v1",
                        "apiKey": "old-key",
                        "models": [{"id": "qwen4-35b-oq6e-mtp"}],
                    }
                }
            }))
            fake_disc = {
                "source": "live",
                "models": [omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", manifest=MANIFEST) | {"loaded": True}],
            }
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with (
                patch.dict(os.environ, env, clear=False),
                patch.object(omlx, "discover_models", return_value=fake_disc),
                patch.object(cli.os, "execvpe") as exec_mock,
            ):
                rc = cli.main(["run", "pi", "--model", "qwen4-6bit", "--base-url", "http://127.0.0.1:9000"])
            self.assertEqual(rc, 0)
            exec_mock.assert_called_once()
            saved = json.loads((pi_dir / "models.json").read_text())
            self.assertEqual(saved["providers"]["omlx"]["baseUrl"], "http://127.0.0.1:9000/v1")

    def test_run_registers_selected_model_even_when_endpoint_and_key_already_match(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            (base_path / "settings.json").write_text(json.dumps({"auth": {"api_key": "alloy_same"}}))
            pi_dir = root / "pi"
            pi_dir.mkdir()
            (pi_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "omlx": {
                        "baseUrl": "http://127.0.0.1:8000/v1",
                        "apiKey": "alloy_same",
                        "models": [{"id": "qwen4-35b-oq6e-mtp"}],
                    }
                }
            }))
            fake_disc = {
                "source": "live",
                "models": [
                    omlx.model_entry_fallback("qwen4-35b-oq6e-mtp", manifest=MANIFEST),
                    omlx.model_entry_fallback("inkling-2-mini-oq4e-mtp", manifest=MANIFEST),
                ],
            }
            env = {
                "OMLX_BASE_PATH": str(base_path),
                "OMLX_API_KEY": "",
                "PI_CODING_AGENT_DIR": str(pi_dir),
                "ALLOY_SYNC_STATE_PATH": str(root / "sync-state.json"),
            }
            with (
                patch.dict(os.environ, env, clear=False),
                patch.object(omlx, "discover_models", return_value=fake_disc),
                patch.object(cli.os, "execvpe") as exec_mock,
            ):
                rc = cli.main(["run", "pi", "--model", "inkling", "--context", "8192", "--base-url", "http://127.0.0.1:8000"])
            self.assertEqual(rc, 0)
            exec_mock.assert_called_once()
            saved_by_id = {m["id"]: m for m in json.loads((pi_dir / "models.json").read_text())["providers"]["omlx"]["models"]}
            self.assertIn("inkling-2-mini-oq4e-mtp", saved_by_id)
            self.assertEqual(saved_by_id["inkling-2-mini-oq4e-mtp"]["contextWindow"], 8192)

    def test_json_commands_keep_download_progress_off_stdout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_path = root / "omlx"
            base_path.mkdir()
            env = {"OMLX_BASE_PATH": str(base_path)}
            fake_snap = lambda **_kw: None
            with (
                patch.dict(os.environ, env, clear=False),
                patch.object(omlx, "compute_hardware_serve_defaults", return_value={"physical_gb": 64.0}),
                patch("huggingface_hub.snapshot_download", side_effect=fake_snap),
            ):
                out_buf, err_buf = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
                    rc = cli.main(["model", "pull", "qwen4-6bit", "--json"])
            self.assertEqual(rc, 0)
            parsed = json.loads(out_buf.getvalue())
            self.assertEqual(len(parsed["downloaded"]), 2)
            self.assertIn("Downloading qwen4-35b-oq6e-mtp", err_buf.getvalue())


if __name__ == "__main__":
    unittest.main()
