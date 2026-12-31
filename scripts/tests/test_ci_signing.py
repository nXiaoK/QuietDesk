import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class SigningMachineTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.keys = Path(home.name) / ".config/QuietDesk/actions"
        self.keys.mkdir(parents=True, mode=0o700)
        self.env = dict(HOME=home.name, PATH=os.environ["PATH"], USE_SIGNING_MAC="true",
                        RUNNER_ENVIRONMENT="self-hosted", RUNNER_OS="macOS", GITHUB_WORKSPACE=str(ROOT),
                        GITHUB_REPOSITORY="nXiaoK/QuietDesk", GITHUB_REF="refs/heads/main",
                        GITHUB_REF_PROTECTED="true", GITHUB_EVENT_NAME="workflow_dispatch",
                        GITHUB_ACTOR="nXiaoK", GITHUB_TRIGGERING_ACTOR="nXiaoK")

    def fixture(self, name, data="fixture-data"):
        path = self.keys / name
        path.write_text(data + "\n")
        path.chmod(0o600)
        return path

    def load(self, kind, verify="true", **overrides):
        result = subprocess.run(["/bin/bash", "-ec", 'source scripts/ci-signing.sh "$1"; ' + verify,
                                 "test", kind], env={**self.env, **overrides}, cwd=ROOT,
                                capture_output=True, text=True)
        self.assertNotIn("fixture-data", result.stdout + result.stderr)
        return result.returncode

    def test_scoped_inputs_and_no_password_fallback(self):
        self.fixture("macos.sha1", "1" * 40)
        self.assertEqual(self.load("macos", 'test "${#QUIETDESK_SIGNING_LEAF_SHA1}" = 40; '
                                   'test -z "${QUIETDESK_CODESIGN_P12_BASE64:-}"',
                                   QUIETDESK_CODESIGN_P12_BASE64="unused"), 0)
        self.fixture("android.p12")
        self.fixture("android.sha256", "2" * 64)
        self.assertNotEqual(self.load("android"), 0)
        self.fixture("android.password", "")
        self.assertNotEqual(self.load("android"), 0)
        self.fixture("android.password")
        self.assertEqual(self.load("android", 'test -f "$QUIETDESK_ANDROID_KEYSTORE"; '
                                   'test "$QUIETDESK_ANDROID_KEYSTORE_PASS" = fixture-data; '
                                   'test -z "${QUIETDESK_UPDATE_SIGNING_KEY:-}"'), 0)
        self.fixture("update.key")
        self.assertEqual(self.load("update", 'test "$QUIETDESK_UPDATE_SIGNING_KEY" = fixture-data'), 0)
        self.assertEqual(self.load("update", 'test "$QUIETDESK_UPDATE_SIGNING_KEY" = existing',
                                   USE_SIGNING_MAC="false", QUIETDESK_UPDATE_SIGNING_KEY="existing"), 0)

    def test_invalid_caller_rejected(self):
        self.fixture("update.key")
        for name, value in (("GITHUB_REF", "refs/tags/v0.8.9"), ("GITHUB_REF_PROTECTED", "false"),
                            ("GITHUB_ACTOR", "other"), ("GITHUB_TRIGGERING_ACTOR", "other"),
                            ("GITHUB_REPOSITORY", "other/QuietDesk"), ("RUNNER_OS", "Linux"),
                            ("GITHUB_EVENT_NAME", "push"), ("RUNNER_ENVIRONMENT", "github-hosted")):
            with self.subTest(key=name):
                self.assertNotEqual(self.load("update", **{name: value}), 0)

    def test_private_files_required_outside_checkout(self):
        key = self.fixture("update.key")
        self.assertNotEqual(self.load("update", GITHUB_WORKSPACE=self.env["HOME"]), 0)
        key.chmod(0o644)
        self.assertNotEqual(self.load("update"), 0)
        key.rename(self.keys / "other")
        key.symlink_to(self.fixture("target"))
        self.assertNotEqual(self.load("update"), 0)

    def test_workflow_routes_only_three_signing_jobs(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertEqual(workflow.count('"quietdesk-release-signing"'), 3)
        self.assertIn("github.ref_protected && github.actor == github.repository_owner", workflow)
        for job in ("macos-package", "android-package", "release"):
            header = workflow.split("\n  " + job + ":\n")[1].split("steps:")[0]
            self.assertIn("github.triggering_actor == github.repository_owner", header)
            self.assertIn('["self-hosted","macOS","ARM64","quietdesk-release-signing"]', header)
        self.assertIn("!inputs.package_only && secrets.QUIETDESK_UPDATE_SIGNING_KEY", workflow)
        self.assertEqual(workflow.count("source scripts/ci-signing.sh update"), 3)
        for line in workflow.splitlines():
            if line.strip().startswith("QUIETDESK_") and "secrets." in line:
                self.assertIn("!inputs.use_signing_mac", line)
