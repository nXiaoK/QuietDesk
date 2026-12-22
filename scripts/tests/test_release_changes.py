import base64
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/release-changes.py"
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("release_changes", SCRIPT)
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)


def make_envelope(payload: dict, key_id: str = "2026-10", sig_len: int = 64, fmt: int = 1) -> str:
    payload_bytes = json.dumps(payload).encode("utf-8")
    return json.dumps({
        "format": fmt,
        "keyID": key_id,
        "payload": base64.b64encode(payload_bytes).decode("ascii"),
        "signature": base64.b64encode(bytes([0xAB]) * sig_len).decode("ascii"),
    })


def sample_payload(platform: str, tag: str = "v0.7.70", version: str = "0.7.70", repo: str = "nXiaoK/QuietDesk") -> dict:
    sha = "a" * 64
    base = {
        "schema": 1,
        "version": version,
        "build": 100,
        "publishedAt": "2026-12-01T00:00:00Z",
        "revision": "1" * 40,
        "releaseNotesURL": f"https://github.com/{repo}/releases/tag/{tag}",
    }
    if platform == "macos":
        return {
            **base,
            "bundleIdentifier": "local.quietdesk.app",
            "minimumSystemVersion": "14.0",
            "archive": {
                "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-macOS-universal.zip",
                "size": 12345,
                "sha256": sha,
            },
        }
    if platform == "windows":
        return {
            **base,
            "appId": "QuietDesk.Windows",
            "packages": {
                "x64": {
                    "portable": {
                        "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-Windows-x64.zip",
                        "size": 12345,
                        "sha256": sha,
                    },
                    "installer": {
                        "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-Windows-x64-Setup.exe",
                        "size": 23456,
                        "sha256": sha,
                    },
                },
            },
        }
    if platform == "ios":
        return {
            **base,
            "bundleIdentifier": "local.quietdesk.mobile",
            "minimumSystemVersion": "17.0",
            "ipa": {
                "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-iOS-unsigned.ipa",
                "size": 12345,
                "sha256": sha,
            },
        }
    if platform == "android":
        return {
            **base,
            "packageName": "local.quietdesk.mobile",
            "minimumSdkInt": 29,
            "packages": {
                "arm64-v8a": {
                    "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-Android-arm64-v8a.apk",
                    "size": 12345,
                    "sha256": sha,
                },
                "universal": {
                    "url": f"https://github.com/{repo}/releases/download/{tag}/QuietDesk-{version}-Android-universal.apk",
                    "size": 23456,
                    "sha256": sha,
                },
            },
        }
    raise AssertionError(platform)


class PathClassificationTests(unittest.TestCase):
    def test_single_platform_paths_trigger_only_their_target(self):
        cases = [
            ("Sources/QuietDesk/App.swift", {"macos"}),
            ("Resources/QuietDesk.icns", {"macos"}),
            ("Resources/DeskDeviceIllustration.jpg", {"macos"}),
            ("build-app.sh", {"macos"}),
            ("scripts/package-app.py", {"macos"}),
            ("windows/app/src/main.rs", {"windows"}),
            ("windows/installer/QuietDesk.iss", {"windows"}),
            ("scripts/build-windows.sh", {"windows"}),
            ("scripts/windows-openssl.sh", {"windows"}),
            ("ios/QuietDeskMobile/App.swift", {"ios"}),
            ("scripts/build-ios.sh", {"ios"}),
            ("android/app/src/main/java/App.java", {"android"}),
            ("scripts/build-android.sh", {"android"}),
            ("linux/client/src/desktop/mod.rs", {"linux"}),
            ("linux/quietdesk.desktop", {"linux"}),
            ("scripts/build-linux-client.sh", {"linux"}),
            ("server/internal/server/server.go", {"server"}),
            ("scripts/build-server.sh", {"server"}),
            (".github/workflows/server-image.yml", {"server"}),
            ("relay/cmd/quietdesk-relay/main.go", {"relay"}),
            ("relay/Dockerfile", {"relay"}),
            ("relay/README.md", {"relay"}),
            ("scripts/build-relay.sh", {"relay"}),
            (".github/workflows/relay-image.yml", {"relay"}),
        ]
        for path, expected in cases:
            with self.subTest(path=path):
                targets, _ = rc.classify_path(path)
                self.assertEqual(targets, frozenset(expected))

    def test_shared_paths_trigger_exact_dependents(self):
        cases = [
            ("version.json", set(rc.TARGETS)),
            ("LICENSE", set(rc.TARGETS)),
            ("scripts/version.py", set(rc.TARGETS)),
            ("account/wire/types.go", {"macos", "windows", "ios", "android", "linux", "server"}),
            ("tailnet/account.go", {"macos", "windows", "ios", "android", "linux"}),
            ("Resources/update-feed.json", {"macos", "windows", "ios", "android"}),
            ("Resources/Tailnet-Licenses.txt", {"macos", "windows", "ios", "android", "linux"}),
            ("Resources/DeskCoast.jpg", {"macos", "windows", "linux"}),
            ("Sources/QuietDeskUpdateTool/main.swift", {"macos", "windows", "ios", "android"}),
            ("Sources/QuietDeskAssist/GuestApp.swift", {"macos"}),
            ("scripts/build-mac-assist.sh", {"macos"}),
            ("protocol/registry.json", {"macos", "windows", "ios", "android"}),
            ("scripts/check-wire-registry.py", {"macos", "windows", "ios", "android"}),
            ("Sources/QuietDeskCore/Network.swift", {"macos", "ios"}),
            ("Package.swift", {"macos", "ios"}),
            ("windows/core/src/lib.rs", {"windows", "android", "linux"}),
            ("scripts/build-windows-assist.sh", {"windows"}),
            ("windows/assist-sdk/src/host.rs", {"windows"}),
            ("Sources/QuietDeskAssistSDK/AssistanceHost.swift", {"macos"}),
            ("windows/Cargo.lock", {"windows", "android", "linux"}),
            ("windows/licenses/THIRD-PARTY-OPUS.txt", {"windows", "android", "linux"}),
            ("scripts/windows-cmake.sh", {"windows", "android"}),
            ("scripts/build-tailnet-mobile.sh", {"ios", "android"}),
            ("relay/protocol.go", {"relay", "server"}),
            ("relay/testdata/ticket-vectors.json", {"relay", "server"}),
        ]
        for path, expected in cases:
            with self.subTest(path=path):
                targets, _ = rc.classify_path(path)
                self.assertEqual(targets, frozenset(expected))

    def test_non_release_paths_produce_no_targets(self):
        ignored = [
            "README.md",
            "README.en.md",
            "prototypes/browser-control/controller.js",
            "windows/labs/rwp75/camera.cpp",
            "examples/assist-host/HostExample.swift",
            "examples/integration-v1/quietdesk_v1.py",
            "scripts/browser-host-checks.cjs",
            "scripts/browser-account-checks.cjs",
            "protocol/README.md",
            "protocol/SessionPeripherals.md",
            "protocol/fixtures/rwp-01/swift.json",
            "AGENTS.md",
            "BUILD-AND-CHECKS.md",
            "docs/account/08-security.md",
            "Checks/RelayChecks.swift",
            "AppChecks/AppChecks.swift",
            "scripts/tests/test_version.py",
            "scripts/run-video-checks.sh",
            "scripts/check-relay-peer-interop.py",
            "scripts/check-connection-reports.py",
            "scripts/run-windows-account-failover-check.sh",
            "scripts/locate-windows-panic.py",
            "scripts/run-quality-preset-media-checks.py",
            "scripts/release-changes.py",
            "scripts/select-macos-runners.py",
            ".github/workflows/ci.yml",
            ".github/workflows/release.yml",
            ".github/workflows/select-macos-runners.yml",
        ]
        result = rc.classify_paths(ignored)
        self.assertFalse(result["any_release"])
        self.assertFalse(result["any_client"])
        self.assertEqual(result["built_targets"], [])

    def test_unknown_path_falls_back_to_all_targets(self):
        targets, reason = rc.classify_path("new-shared-module/config.json")
        self.assertEqual(targets, rc.ALL_TARGETS)
        self.assertIn("conservative", reason)

    def test_every_tracked_repo_file_is_explicitly_classified(self):
        tracked = subprocess.check_output(["git", "-C", str(ROOT), "ls-files"], text=True).splitlines()
        unclassified = [path for path in tracked if rc.classify_path(path)[1].startswith("unclassified")]
        self.assertEqual(unclassified, [])


class GitDetectionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.repo = Path(self.temporary.name)
        self._git("init", "-b", "main")
        self._git("config", "user.name", "Test")
        self._git("config", "user.email", "test@example.com")

    def tearDown(self):
        self.temporary.cleanup()

    def _git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], text=True, stderr=subprocess.DEVNULL).strip()

    def _commit(self, rel_path: str, content: str, message: str):
        target = self.repo / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        self._git("add", rel_path)
        self._git("commit", "-m", message)

    def test_no_previous_tag_builds_all_targets(self):
        self._commit("README.md", "init\n", "init")
        result = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.1.0")
        self.assertEqual(result["mode"], "auto-initial")
        self.assertEqual(result["previous_tag"], "")
        self.assertEqual(result["built_targets"], list(rc.TARGETS))

    def test_auto_detects_single_platform_and_re_runs_after_tagging(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.7.70", "-m", "QuietDesk 0.7.70")
        self._commit("ios/QuietDeskMobile/View.swift", "// change\n", "ios change")

        first = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.7.71")
        self.assertEqual(first["previous_tag"], "v0.7.70")
        self.assertEqual(first["built_targets"], ["ios"])
        self.assertTrue(first["any_release"])
        self.assertTrue(first["any_client"])

        # Simulate a retry after v0.7.71 was already tagged on HEAD
        self._git("tag", "-a", "v0.7.71", "-m", "QuietDesk 0.7.71")
        retry = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.7.71")
        self.assertEqual(retry["previous_tag"], "v0.7.70")
        self.assertEqual(retry["built_targets"], ["ios"])

    def test_doc_only_commit_skips_release_and_accumulates_into_next_change(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.7.70", "-m", "QuietDesk 0.7.70")
        self._commit("docs/notes.md", "docs update\n", "docs")

        docs_only = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.7.71")
        self.assertFalse(docs_only["any_release"])
        self.assertEqual(docs_only["built_targets"], [])

        self._commit("server/internal/web/admin.go", "// web\n", "server change")
        with_server = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.7.71")
        self.assertTrue(with_server["any_release"])
        self.assertFalse(with_server["any_client"])
        self.assertEqual(with_server["built_targets"], ["server"])

    def test_linux_only_change_releases_without_the_macos_publishing_runner(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.7.70", "-m", "QuietDesk 0.7.70")
        self._commit("linux/client/src/main.rs", "// change\n", "linux change")
        result = rc.detect_changes(self.repo, targets_arg="auto", current_tag="v0.7.71")
        self.assertEqual(result["built_targets"], ["linux"])
        self.assertTrue(result["any_release"])
        self.assertFalse(result["any_client"])

    def test_manual_targets_and_cli_github_output(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.7.70", "-m", "QuietDesk 0.7.70")
        output_file = self.repo / "gh_output.txt"
        summary_file = self.repo / "summary.md"

        env = {**os.environ, "GITHUB_OUTPUT": str(output_file)}
        res = subprocess.run(
            [
                "python3", str(SCRIPT), "detect",
                "--root", str(self.repo),
                "--targets", "windows,relay",
                "--current-tag", "v0.7.71",
                "--github-output",
                "--summary-file", str(summary_file),
            ],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(res.stdout)
        self.assertEqual(parsed["built_targets"], ["windows", "relay"])

        lines = dict(line.split("=", 1) for line in output_file.read_text().splitlines() if "=" in line)
        self.assertEqual(lines["windows"], "true")
        self.assertEqual(lines["relay"], "true")
        self.assertEqual(lines["macos"], "false")
        self.assertEqual(lines["any_release"], "true")
        self.assertEqual(lines["any_client"], "true")
        self.assertEqual(lines["previous_tag"], "v0.7.70")
        self.assertEqual(lines["built_targets"], "windows,relay")
        self.assertIn("Release target detection", summary_file.read_text())


class ManifestValidationAndNotesTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.config = self.root / "update-feed.json"
        self.config.write_text(json.dumps({
            "feedURL": "https://github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json",
            "publicKeys": [{"id": "2026-10", "key": base64.b64encode(bytes(range(32))).decode("ascii")}],
        }))

    def tearDown(self):
        self.temporary.cleanup()

    def test_validates_all_four_platform_envelopes(self):
        for platform in rc.CLIENT_TARGETS:
            with self.subTest(platform=platform):
                manifest = self.root / rc.CLIENT_MANIFEST_NAMES[platform]
                manifest.write_text(make_envelope(sample_payload(platform, tag="v0.7.68", version="0.7.68")))
                info = rc.inspect_manifest(platform, manifest, "nXiaoK/QuietDesk", self.config)
                self.assertEqual(info["version"], "0.7.68")
                self.assertEqual(info["tag"], "v0.7.68")
                self.assertEqual(info["keyID"], "2026-10")

    def test_rejects_bad_carried_manifests(self):
        manifest = self.root / "bad.json"

        # Unknown keyID
        manifest.write_text(make_envelope(sample_payload("macos"), key_id="wrong-key"))
        with self.assertRaisesRegex(ValueError, "keyID"):
            rc.inspect_manifest("macos", manifest, "nXiaoK/QuietDesk", self.config)

        # Wrong signature byte length
        manifest.write_text(make_envelope(sample_payload("macos"), sig_len=32))
        with self.assertRaisesRegex(ValueError, "64 bytes"):
            rc.inspect_manifest("macos", manifest, "nXiaoK/QuietDesk", self.config)

        # Untrusted repository URL
        manifest.write_text(make_envelope(sample_payload("ios", repo="evil/QuietDesk")))
        with self.assertRaisesRegex(ValueError, "repository"):
            rc.inspect_manifest("ios", manifest, "nXiaoK/QuietDesk", self.config)

        # Inconsistent tags across Android ABIs
        bad_android = sample_payload("android", tag="v0.7.70", version="0.7.70")
        bad_android["packages"]["universal"]["url"] = (
            "https://github.com/nXiaoK/QuietDesk/releases/download/v0.7.69/QuietDesk-0.7.69-Android-universal.apk"
        )
        manifest.write_text(make_envelope(bad_android))
        with self.assertRaisesRegex(ValueError, "inconsistent"):
            rc.inspect_manifest("android", manifest, "nXiaoK/QuietDesk", self.config)

    def test_render_notes_resolves_multi_hop_origin_tags_and_is_idempotent(self):
        dist = self.root / "dist"
        dist.mkdir()
        # macOS was updated at v0.7.68, Windows at v0.7.69, Android at v0.7.70
        (dist / rc.CLIENT_MANIFEST_NAMES["macos"]).write_text(
            make_envelope(sample_payload("macos", tag="v0.7.68", version="0.7.68"))
        )
        (dist / rc.CLIENT_MANIFEST_NAMES["windows"]).write_text(
            make_envelope(sample_payload("windows", tag="v0.7.69", version="0.7.69"))
        )
        (dist / rc.CLIENT_MANIFEST_NAMES["android"]).write_text(
            make_envelope(sample_payload("android", tag="v0.7.70", version="0.7.70"))
        )
        # Releases list: v0.7.70 only had Android, v0.7.69 had Server, v0.7.67 had Relay, v0.7.71 is draft
        releases_json = self.root / "releases.json"
        releases_json.write_text(json.dumps([
            {"tag_name": "v0.7.71", "draft": True, "assets": [{"name": "QuietDesk-Server-0.7.71-linux-amd64.tar.gz"}]},
            {"tag_name": "v0.7.70", "draft": False, "assets": [{"name": "QuietDesk-0.7.70-Android-universal.apk"}]},
            {"tag_name": "v0.7.69", "draft": False, "assets": [{"name": "QuietDesk-Server-0.7.69-linux-amd64.tar.gz"}]},
            {"tag_name": "v0.7.67", "draft": False, "assets": [{"name": "QuietDesk-Relay-0.7.67-linux-amd64.tar.gz"}]},
        ]))

        original = "## What's Changed\n* Fix iOS touch scroll\n"
        rendered = rc.render_release_notes(
            version="0.7.71",
            tag="v0.7.71",
            repository="nXiaoK/QuietDesk",
            built_targets=["ios"],
            manifest_dir=dist,
            previous_tag="v0.7.70",
            releases_json_path=releases_json,
            existing_notes=original,
        )
        self.assertIn("| iOS | 本次更新 | `v0.7.71`（见下方附件） |", rendered)
        self.assertIn("| macOS | 未改动（沿用） | [v0.7.68](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.68) |", rendered)
        self.assertIn("| Windows | 未改动（沿用） | [v0.7.69](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.69) |", rendered)
        self.assertIn("| Android | 未改动（沿用） | [v0.7.70](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.70) |", rendered)
        self.assertIn("| Account Server | 未改动（沿用） | [v0.7.69](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.69) |", rendered)
        self.assertIn("| Relay | 未改动（沿用） | [v0.7.67](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.67) |", rendered)
        self.assertIn("| Linux | 未改动 | 尚无发布包 |", rendered)
        releases = json.loads(releases_json.read_text())
        releases.append({"tag_name": "v0.7.66", "draft": False, "assets": [{"name": "quietdesk-client_0.7.66-90_amd64.deb"}]})
        later = self.root / "later-releases.json"
        later.write_text(json.dumps(releases))
        self.assertIn(
            "| Linux | 未改动（沿用） | [v0.7.66](https://github.com/nXiaoK/QuietDesk/releases/tag/v0.7.66) |",
            rc.render_release_notes(version="0.7.71", tag="v0.7.71", repository="nXiaoK/QuietDesk", built_targets=["ios"],
                                    manifest_dir=dist, previous_tag="v0.7.70", releases_json_path=later),
        )
        self.assertIn("未改动客户端已自动沿用对应版本的更新清单", rendered)
        self.assertIn("Fix iOS touch scroll", rendered)

        # Idempotent re-render
        re_rendered = rc.render_release_notes(
            version="0.7.71",
            tag="v0.7.71",
            repository="nXiaoK/QuietDesk",
            built_targets=["ios"],
            manifest_dir=dist,
            previous_tag="v0.7.70",
            releases_json_path=releases_json,
            existing_notes=rendered,
        )
        self.assertEqual(rendered, re_rendered)
        self.assertEqual(re_rendered.count("## 本次打包范围"), 1)

        # strip-notes restores clean changelog
        stripped = subprocess.run(
            ["python3", str(SCRIPT), "strip-notes"],
            input=rendered,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(stripped.stdout, original)

    def test_render_notes_full_release_omits_carry_forward_disclaimer(self):
        rendered = rc.render_release_notes(
            version="0.7.71",
            tag="v0.7.71",
            repository="nXiaoK/QuietDesk",
            built_targets=list(rc.TARGETS),
            existing_notes="Full release notes\n",
        )
        self.assertNotIn("未改动", rendered)
        self.assertIn("Full release notes", rendered)


if __name__ == "__main__":
    unittest.main()
