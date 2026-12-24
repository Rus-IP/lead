#!/usr/bin/env python3
"""Unit tests for Lead scripts/ci/ci_build.py (mocked, no network)."""
from __future__ import annotations

import json
import os
import re
import signal
import sys
import tempfile
import types
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ci_build as cb  # noqa: E402

WORKFLOW = os.environ.get(
    "LEAD_WORKFLOW_PATH",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".github", "workflows", "build.yml"),
)


class PureLogicTests(unittest.TestCase):
    def test_version_tag_from_control(self):
        text = "Package: com.w3ltyyy.lead\nName: Lead\nVersion: 2.0.3\nArchitecture: iphoneos-arm\n"
        self.assertEqual(cb.version_tag_from_control_text(text), "Lead 2.0.3")
        self.assertEqual(cb.version_tag_from_control_text("Name: Lead\n"), "")

    def test_step_limit_and_keys(self):
        self.assertEqual(cb.step_keys(["a", "b", "a"]), ["a", "b", "a #2"])
        self.assertEqual(cb.step_limit([100, 100, 100], [], 900), (300, "mean of 3 runs"))
        self.assertEqual(cb.step_limit([], [], 600), (600, "no norm: first build, ceilings"))

    def test_parse_ts_python39_safe(self):
        self.assertEqual(cb.parse_ts("2026-12-23T08:00:00.5z").microsecond, 500000)
        self.assertEqual(cb.parse_ts("2026-12-23T08:00:00.123456789Z").microsecond, 123456)
        self.assertIsNone(cb.parse_ts(None))

    def test_classify_capacity_transient_failed(self):
        self.assertEqual(
            cb.classify("Set up job", "The job was not acquired by Runner of type hosted", "failure"),
            "capacity",
        )
        self.assertEqual(
            cb.classify("Build packages", "Due to capacity constraints, jobs targeting macOS arm64", "failure"),
            "capacity",
        )
        self.assertEqual(cb.classify("Inject into IPA", "curl: (28) Operation timed out", "failure"), "transient")
        self.assertEqual(cb.classify("Build packages", "error: cannot find type", "failure"), "failed")
        self.assertEqual(cb.classify("x", "", "success"), "success")

    def test_ceilings_match_workflow(self):
        with open(WORKFLOW, encoding="utf-8") as f:
            text = f.read()
        found = {}
        for block in re.split(r"\n            - ", text)[1:]:
            name = re.search(r"^name: (.+)", block)
            tm = re.search(r"^\s+timeout-minutes: (\d+)", block, re.M)
            if name and tm:
                found[name.group(1).strip()] = int(tm.group(1))
        self.assertEqual(found, cb.CEILINGS_MIN)
        self.assertIn(f"timeout-minutes: {cb.JOB_CEILING_MIN}\n", text)

    def test_parse_backend(self):
        self.assertEqual(cb.parse_backend(None), "auto")
        self.assertEqual(cb.parse_backend("GH"), "gh")
        self.assertEqual(cb.parse_backend("codemagic"), "codemagic")
        with self.assertRaises(ValueError):
            cb.parse_backend("invalid")

    def test_gh_and_git_bot_required_unless_override(self):
        with mock.patch("shutil.which", return_value=None), mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("ALLOW_PERSONAL_GH", None)
            with self.assertRaises(RuntimeError):
                cb.resolve_gh_bin()
            with self.assertRaises(RuntimeError):
                cb.resolve_git_net_bin()
        with mock.patch("shutil.which", return_value=None), mock.patch.dict(
            os.environ, {"ALLOW_PERSONAL_GH": "1"}, clear=False
        ):
            self.assertEqual(cb.resolve_gh_bin(), "gh")
            self.assertEqual(cb.resolve_git_net_bin(), "git")

    def test_resolve_codemagic_app_id_from_env_and_local_ci_json(self):
        self.assertEqual(cb.resolve_codemagic_app_id(env={"CODEMAGIC_APP_ID": "env-id"}), "env-id")
        with tempfile.TemporaryDirectory() as tmp:
            rules = os.path.join(tmp, ".agents", "rules")
            os.makedirs(rules)
            with open(os.path.join(rules, "ci.json"), "w", encoding="utf-8") as f:
                json.dump({"codemagic_app_id": "file-id-123"}, f)
            with mock.patch.object(cb, "_git_main_repo_dir", return_value=tmp):
                self.assertEqual(cb.resolve_codemagic_app_id(env={}), "file-id-123")


def _fake_cm_module(build_status="finished"):
    mod = types.SimpleNamespace()

    class CodemagicBuildError(RuntimeError):
        def __init__(self, msg, status="failed"):
            super().__init__(msg)
            self.status = status

    class CodemagicSignalError(RuntimeError):
        pass

    mod.CodemagicBuildError = CodemagicBuildError
    mod.CodemagicSignalError = CodemagicSignalError
    mod.get_api_token = mock.Mock(return_value="fake-token")
    mod.trigger_build = mock.Mock(return_value="cm-build-42")
    mod.cancel_build = mock.Mock(return_value=True)
    if build_status == "finished":
        mod.poll_build = mock.Mock(
            return_value={
                "status": "finished",
                "commit": {"hash": "999888777666555"},
                "artefacts": [{"name": "Lead-injected.ipa", "url": "/artifacts/sec/Lead-injected.ipa"}],
            }
        )
    else:
        mod.poll_build = mock.Mock(side_effect=CodemagicBuildError("failed", status=build_status))
    mod.create_artifact_public_url = mock.Mock(return_value=("Lead-injected.ipa", "https://api.codemagic.io/signed"))
    mod.publish_to_feather = mock.Mock(return_value="PUBLISHED app=swiftgram track=feat version='Lead 2.0.3 · 9998887'")
    return mod


class BackendFlowTests(unittest.TestCase):
    def setUp(self):
        self._orig_cwd = os.getcwd()
        self.tmp = tempfile.TemporaryDirectory()
        self.sdir = self.tmp.name

    def tearDown(self):
        os.chdir(self._orig_cwd)
        self.tmp.cleanup()
        cb.ACTIVE.update(backend=None, repo=None, run=None, cm=None, cm_token=None)

    def test_auto_falls_back_to_codemagic_after_gh_queue_timeouts_without_locking_out(self):
        fake_cm = _fake_cm_module("finished")
        env = {"CI_BACKEND": "auto", "PUBLISH": "true", "QUEUE_LIMIT": "1", "CODEMAGIC_APP_ID": "lead-app-id"}
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(cb, "sh", return_value=self.tmp.name), \
             mock.patch.object(cb, "resolve_gh_bin", return_value="gh-bot"), \
             mock.patch.object(cb, "preflight", return_value="abcdef1234567890"), \
             mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
             mock.patch.object(cb, "state_dir", return_value=self.sdir), \
             mock.patch.object(cb, "history", return_value=[]), \
             mock.patch.object(cb, "dispatch_gh", side_effect=["1001", "1002"]), \
             mock.patch.object(cb, "wait_for_runner", return_value=False), \
             mock.patch.object(cb, "branch_has_file", return_value=True), \
             mock.patch.object(cb, "load_codemagic", return_value=fake_cm), \
             mock.patch.object(cb, "say"):
            rc = cb.main(["feat/swiftgram-13.2", "short", "notes"])
        self.assertEqual(rc, 0)
        fake_cm.trigger_build.assert_called_once_with("lead-app-id", cb.CODEMAGIC_WORKFLOW_ID, "feat/swiftgram-13.2", token="fake-token")
        # Prefers build["commit"]["hash"][:7] over pre-trigger sha[:7].
        self.assertEqual(fake_cm.publish_to_feather.call_args[1]["short_sha"], "9998887")
        self.assertEqual(cb.load_json(os.path.join(self.sdir, "failures.json"), []), [])

    def test_auto_falls_back_to_codemagic_after_gh_capacity_failure(self):
        fake_cm = _fake_cm_module("finished")
        env = {"CI_BACKEND": "auto", "PUBLISH": "false", "CODEMAGIC_APP_ID": "lead-app-id"}
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(cb, "sh", return_value=self.tmp.name), \
             mock.patch.object(cb, "preflight", return_value="abcdef1234567890"), \
             mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
             mock.patch.object(cb, "state_dir", return_value=self.sdir), \
             mock.patch.object(cb, "history", return_value=[]), \
             mock.patch.object(cb, "dispatch_gh", side_effect=["2001", "2002"]), \
             mock.patch.object(cb, "wait_for_runner", return_value=True), \
             mock.patch.object(cb, "watch_gh", return_value=("capacity", "not acquired")), \
             mock.patch.object(cb, "branch_has_file", return_value=True), \
             mock.patch.object(cb, "load_codemagic", return_value=fake_cm), \
             mock.patch.object(cb, "say"):
            rc = cb.main(["feat/swiftgram-13.2", "short", "notes"])
        self.assertEqual(rc, 0)
        fake_cm.trigger_build.assert_called_once()
        fake_cm.publish_to_feather.assert_not_called()
        self.assertEqual(cb.load_json(os.path.join(self.sdir, "failures.json"), []), [])

    def test_gh_publish_false_verifies_lead_ipa_artifact_exists(self):
        env = {"CI_BACKEND": "gh", "PUBLISH": "false"}
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(cb, "sh", return_value=self.tmp.name), \
             mock.patch.object(cb, "preflight", return_value="abcdef1234567890"), \
             mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
             mock.patch.object(cb, "state_dir", return_value=self.sdir), \
             mock.patch.object(cb, "history", return_value=[]), \
             mock.patch.object(cb, "dispatch_gh", return_value="5001"), \
             mock.patch.object(cb, "wait_for_runner", return_value=True), \
             mock.patch.object(cb, "watch_gh", return_value=("success", "")), \
             mock.patch.object(cb, "run_has_artifact", return_value=False), \
             mock.patch.object(cb, "say"):
            rc = cb.main(["feat/swiftgram-13.2"])
        self.assertEqual(rc, 1)

    def test_codemagic_direct_fails_fast_when_codemagic_yaml_missing(self):
        fake_cm = _fake_cm_module("finished")
        env = {"CI_BACKEND": "codemagic", "PUBLISH": "false", "CODEMAGIC_APP_ID": "lead-app-id"}
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(cb, "sh", return_value=self.tmp.name), \
             mock.patch.object(cb, "preflight", return_value="abcdef1234567890"), \
             mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
             mock.patch.object(cb, "state_dir", return_value=self.sdir), \
             mock.patch.object(cb, "branch_has_file", return_value=False), \
             mock.patch.object(cb, "load_codemagic", return_value=fake_cm), \
             mock.patch.object(cb, "say"):
            rc = cb.main(["old-branch"])
        self.assertEqual(rc, 2)
        fake_cm.trigger_build.assert_not_called()

    def test_real_failure_records_cache_and_refuses_blind_rerun(self):
        fake_cm = _fake_cm_module("failed")
        env = {"CI_BACKEND": "codemagic", "PUBLISH": "false", "CODEMAGIC_APP_ID": "lead-app-id"}
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch.object(cb, "sh", return_value=self.tmp.name), \
             mock.patch.object(cb, "preflight", return_value="deadbeef12345678"), \
             mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
             mock.patch.object(cb, "state_dir", return_value=self.sdir), \
             mock.patch.object(cb, "branch_has_file", return_value=True), \
             mock.patch.object(cb, "load_codemagic", return_value=fake_cm), \
             mock.patch.object(cb, "say"):
            rc1 = cb.main(["feat/swiftgram-13.2"])
            rc2 = cb.main(["feat/swiftgram-13.2"])
        self.assertEqual(rc1, 1)
        self.assertEqual(rc2, 3)

    def test_dry_run_auto_and_codemagic(self):
        fake_cm = _fake_cm_module("finished")
        for mode in ("auto", "codemagic"):
            with mock.patch.dict(
                os.environ, {"CI_BACKEND": mode, "DRY_RUN": "1", "CODEMAGIC_APP_ID": "lead-app-id"}, clear=False
            ), \
                 mock.patch.object(cb, "sh", return_value=self.tmp.name), \
                 mock.patch.object(cb, "preflight", return_value="abcdef1234567890"), \
                 mock.patch.object(cb, "read_version_tag", return_value="Lead 2.0.3"), \
                 mock.patch.object(cb, "state_dir", return_value=self.sdir), \
                 mock.patch.object(cb, "history", return_value=[]), \
                 mock.patch.object(cb, "branch_has_file", return_value=True), \
                 mock.patch.object(cb, "load_codemagic", return_value=fake_cm), \
                 mock.patch.object(cb, "say"):
                self.assertEqual(cb.main(["feat/swiftgram-13.2"]), 0)

    def test_signal_handler_uses_cached_cm_without_importing(self):
        fake_cm = _fake_cm_module("finished")
        cb.ACTIVE.update(backend="codemagic", repo=None, run="cm-99", cm=fake_cm, cm_token="tok-99")
        with mock.patch.object(cb, "load_codemagic", side_effect=AssertionError("must not load in signal")), \
             mock.patch.object(cb, "say"):
            with self.assertRaises(SystemExit) as ctx:
                cb.on_signal(signal.SIGTERM, None)
        self.assertEqual(ctx.exception.code, 143)
        fake_cm.cancel_build.assert_called_once_with("cm-99", token="tok-99")


if __name__ == "__main__":
    unittest.main(verbosity=1)
