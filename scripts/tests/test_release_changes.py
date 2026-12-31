import base64
import hashlib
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


class PathClassificationTests(unittest.TestCase):
    def test_single_platform_paths_trigger_only_their_target(self):
        cases = [
            ("Sources/QuietDesk/App.swift", {"macos"}),
            ("Resources/QuietDesk.icns", {"macos"}),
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
            ("relay/cmd/quietdesk-relay/main.go", {"relay"}),
            ("relay/Dockerfile", {"relay"}),
            ("relay/README.md", {"relay"}),
            ("scripts/build-relay.sh", {"relay"}),
            ("scripts/publish_relay_image.py", {"relay"}),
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
            ("scripts/ci-signing.sh", set(rc.TARGETS)),
            ("account/wire/types.go", {"macos", "windows", "ios", "android", "linux"}),
            ("account-helper/account.go", {"macos", "windows", "ios", "android", "linux"}),
            ("Resources/update-feed.json", {"macos", "windows", "ios", "android", "linux"}),
            ("Resources/AccountHelper-Licenses.txt", {"macos", "windows", "ios", "android", "linux"}),
            ("Sources/QuietDeskUpdateTool/main.swift", {"macos", "windows", "ios", "android", "linux"}),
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
            ("windows/Cargo.lock", {"macos", "windows", "android", "linux"}),
            ("desktop/src/App.tsx", {"macos", "windows", "linux"}),
            ("desktop/src-tauri/src/lib.rs", {"macos", "windows", "linux"}),
            ("desktop/native/src/browser.rs", {"windows", "linux"}),
            ("desktop/protocol/src/lib.rs", {"macos", "windows", "linux"}),
            ("scripts/build-workspace-ui.sh", {"macos", "windows", "linux"}),
            ("Resources/DeskDeviceIllustration.jpg", {"macos", "windows", "linux"}),
            ("ios/QuietDeskMobile/Assets.xcassets/QuietDeskBrand.imageset/QuietDeskBrand.png", {"macos", "windows", "ios", "linux"}),
            ("windows/licenses/THIRD-PARTY-OPUS.txt", {"windows", "android", "linux"}),
            ("scripts/windows-cmake.sh", {"windows", "android"}),
            ("scripts/build-account-helper-mobile.sh", {"ios", "android"}),
            ("relay/protocol.go", {"relay"}),
            ("relay/testdata/ticket-vectors.json", {"relay"}),
        ]
        for path, expected in cases:
            with self.subTest(path=path):
                targets, _ = rc.classify_path(path)
                self.assertEqual(targets, frozenset(expected))

    def test_non_release_paths_produce_no_targets(self):
        ignored = [
            "README.md",
            "README.en.md",
            "windows/labs/rwp75/camera.cpp",
            "examples/assist-host/HostExample.swift",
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
            "scripts/check-android-localization.py",
            "scripts/locate-windows-panic.py",
            "scripts/run-media-path-lab.sh",
            "AppChecks/MediaPathLab/go.mod",
            "AppChecks/MediaPathLab/Runner.swift",
            "scripts/run-quality-preset-media-checks.py",
            "scripts/local_package.py",
            "scripts/local_release.py",
            "scripts/local_manifests.py",
            "scripts/release-changes.py",
            "scripts/select-macos-runners.py",
            ".github/workflows/ci.yml",
            ".github/workflows/release.yml",
            ".github/workflows/select-macos-runners.yml",
        ]
        for path in ignored:
            with self.subTest(path=path):
                self.assertFalse(rc.classify_path(path)[0])

    def test_unknown_path_falls_back_to_all_targets(self):
        targets, reason = rc.classify_path("new-shared-module/config.json")
        self.assertEqual(targets, rc.ALL_TARGETS)
        self.assertIn("conservative", reason)

    def test_every_tracked_repo_file_is_explicitly_classified(self):
        tracked = subprocess.check_output(["git", "-C", str(ROOT), "ls-files"], text=True).splitlines()
        unclassified = [path for path in tracked if rc.classify_path(path)[1].startswith("unclassified")]
        self.assertEqual(unclassified, [])


PACKAGES = {
    "macos": ["QuietDesk-@-macOS-universal.dmg", "QuietDesk-@-macOS-universal.zip"],
    "windows": [f"QuietDesk-@-Windows-{arch}{ext}" for arch in ("arm64", "x64") for ext in (".zip", "-Setup.exe")],
    "ios": ["QuietDesk-@-iOS-unsigned.ipa"],
    "android": ["QuietDesk-@-Android-universal.apk", "QuietDesk-@-Android-arm64-v8a.apk"],
    "linux": ["quietdesk-client_@-273_amd64.deb", "quietdesk-client_@-273_arm64.deb"],
    "relay": ["QuietDesk-Relay-@-linux-amd64.tar.gz", "QuietDesk-Relay-@-linux-arm64.tar.gz"],
}
REPOSITORY = "nXiaoK/QuietDesk"


def release(tag, targets=rc.TARGETS, draft=False, prerelease=False):
    names = [name.replace("@", tag[1:]) for t in targets for name in PACKAGES[t]]
    return {
        "tag_name": tag, "draft": draft, "prerelease": prerelease,
        "assets": [{"name": name, "size": 1234, "digest": "sha256:" + "a" * 64}
                   for name in names + list(rc.CLIENT_MANIFEST_NAMES.values())],
    }


def inventory(tag="v0.8.5"):
    return {tag: {asset["name"]: asset for asset in release(tag)["assets"]}}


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

    def test_no_stable_tag_builds_all_targets_including_relay(self):
        self._commit("README.md", "init\n", "init")
        self._git("tag", "v0.8.5")
        result = rc.detect_changes(self.repo, {}, "", "v0.8.6")
        self.assertEqual(result["mode"], "auto-initial")
        self.assertEqual(result["previous_tag"], "")
        self.assertEqual(result["built_targets"], ["macos", "windows", "ios", "android", "linux", "relay"])
        with self.assertRaisesRegex(ValueError, "first release"):
            rc.detect_changes(self.repo, {}, "", "v0.8.6", targets_arg="windows")
        with self.assertRaisesRegex(ValueError, "Unsupported target"):
            rc.parse_targets_argument("private")

    def test_detects_omitted_changes_since_last_actual_stable_build(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.8.5", "-m", "All targets")
        self._commit("ios/QuietDeskMobile/View.swift", "// changed\n", "ios")
        self._git("tag", "v0.8.6")
        self._commit("relay/server.go", "// changed\n", "relay only release")
        self._git("tag", "v0.8.7")
        self._commit("android/app/build.gradle", "// changed\n", "android")
        self._git("tag", "v0.8.8")
        path = self.repo / "inventory.json"
        path.write_text(json.dumps([release("v0.8.5"), release("v0.8.6", prerelease=True),
                                    release("v0.8.7", ["relay"]), release("v0.8.8", draft=True)]))
        releases = rc.stable_inventory(path)
        result = rc.detect_changes(self.repo, releases, "v0.8.7", "v0.8.8")
        self.assertEqual(result["previous_tag"], "v0.8.7")
        self.assertEqual(result["baselines"]["ios"], "v0.8.5")
        self.assertEqual(result["baselines"]["relay"], "v0.8.7")
        self.assertEqual(result["built_targets"], ["ios", "android"])
        for wrong in ["", "v0.8.5", "v0.8.6", "v0.8.8", "v0.8.9"]:
            with self.subTest(wrong=wrong), self.assertRaises(ValueError):
                rc.detect_changes(self.repo, releases, wrong, "v0.8.8")

    def test_single_platform_artifacts_need_no_existing_release(self):
        self._commit("README.md", "initial", "base")
        for target in rc.TARGETS:
            with self.subTest(target=target):
                args = self.repo, {}, "", "v0.8.9", target
                result = rc.detect_changes(*args, package_only=True)
                self.assertEqual(result["built_targets"], [target])
                summary = rc.format_detect_summary(result, "v0.8.9")
                self.assertIn("artifacts only", summary)
                self.assertNotIn("carry forward", summary)
                with self.assertRaisesRegex(ValueError, "first release"):
                    rc.detect_changes(*args)

    def test_doc_only_skips_and_linux_update_signs_only_its_own_manifest(self):
        self._commit("README.md", "base", "base")
        self._git("tag", "v0.8.5")
        self._commit("docs/changes.md", "more docs", "docs")
        args = self.repo, inventory(), "v0.8.5", "v0.8.6"
        self.assertFalse(rc.detect_changes(*args)["any_release"])
        self._commit("linux/client/src/main.rs", "new UI", "linux")
        result = rc.detect_changes(*args)
        self.assertEqual(result["built_targets"], ["linux"])
        self.assertTrue(result["any_client"])

    def test_cross_platform_rename_selects_both_targets(self):
        self._commit("linux/client/new.txt", "data", "linux")
        self._git("tag", "v0.8.5")
        (self.repo / "ios").mkdir()
        self._git("mv", "linux/client/new.txt", "ios/new.txt")
        self._git("commit", "-m", "move")
        result = rc.detect_changes(self.repo, inventory(), "v0.8.5", "v0.8.6")
        self.assertEqual(result["built_targets"], ["ios", "linux"])

    def test_manual_targets_and_cli_github_output(self):
        self._commit("README.md", "v1\n", "base")
        self._git("tag", "-a", "v0.8.5", "-m", "QuietDesk 0.8.5")
        output_file = self.repo / "gh_output.txt"
        summary_file = self.repo / "summary.md"
        releases_file = self.repo / "releases.json"
        releases_file.write_text(json.dumps([release("v0.8.5")]))
        subprocess.run(
            [sys.executable, str(SCRIPT), "detect", "--root", str(self.repo), "--targets", "windows,relay",
             "--current-tag", "v0.8.6", "--stable-tag", "v0.8.5", "--releases-json", str(releases_file),
             "--github-output", "--summary-file", str(summary_file)],
            env={**os.environ, "GITHUB_OUTPUT": str(output_file)}, capture_output=True, text=True, check=True,
        )
        lines = dict(line.split("=", 1) for line in output_file.read_text().splitlines())
        self.assertEqual(lines["windows"], "true")
        self.assertEqual(lines["relay"], "true")
        self.assertEqual(lines["macos"], "false")
        self.assertEqual(lines["any_client"], "true")
        self.assertEqual(lines["previous_tag"], "v0.8.5")
        self.assertEqual(lines["built_targets"], "windows,relay")
        self.assertIn("Release target detection", summary_file.read_text())


class ManifestValidationAndNotesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config = self.root / "feed.json"
        self.secret = self.root / "ephemeral"
        subprocess.run([rc.openssl(), "genpkey", "-algorithm", "ED25519", "-out", self.secret], check=True)
        public = subprocess.check_output([rc.openssl(), "pkey", "-in", self.secret, "-pubout", "-outform", "DER"])
        self.config.write_text(json.dumps({
            "publicKeys": [{"id": "fixture", "key": base64.b64encode(public[-32:]).decode("ascii")}],
        }))

    def manifest(self, platform, sha="a" * 64, **overrides):
        payload = {"schema": 1, "version": "0.8.5", "build": 273,
                   "releaseNotesURL": f"https://github.com/{REPOSITORY}/releases/tag/v0.8.5"}

        def entry(suffix):
            return {"size": 1234, "sha256": sha,
                    "url": f"https://github.com/{REPOSITORY}/releases/download/v0.8.5/QuietDesk-0.8.5-{suffix}"}

        if platform == "macos":
            payload["bundleIdentifier"] = "local.quietdesk.app"
            payload["archive"] = entry("macOS-universal.zip")
        elif platform == "windows":
            payload["appId"] = "QuietDesk.Windows"
            payload["packages"] = {arch: {"portable": entry(f"Windows-{arch}.zip"),
                                          "installer": entry(f"Windows-{arch}-Setup.exe")}
                                   for arch in ("arm64", "x64")}
        elif platform == "ios":
            payload["bundleIdentifier"] = "local.quietdesk.mobile"
            payload["ipa"] = entry("iOS-unsigned.ipa")
        elif platform == "linux":
            payload.pop("releaseNotesURL")
            payload["packages"] = {a: dict(entry(""), url=f"https://github.com/{REPOSITORY}/releases/download/v0.8.5/quietdesk-client_0.8.5-273_{a}.deb")
                                   for a in ("amd64", "arm64")}
        elif platform == "android":
            payload["packageName"] = "local.quietdesk.mobile"
            payload["packages"] = {abi: entry(f"Android-{abi}.apk") for abi in ("universal", "arm64-v8a")}
        payload.update(overrides)
        data = json.dumps(payload).encode()
        message = self.root / "message"
        label = "" if platform == "macos" else f"-{platform}"
        message.write_bytes(f"QuietDesk{label}-update-v1\n".encode() + data)
        sig = subprocess.check_output([rc.openssl(), "pkeyutl", "-sign", "-rawin", "-inkey", self.secret, "-in", message])
        path = self.root / rc.CLIENT_MANIFEST_NAMES[platform]
        path.write_text(json.dumps({"format": 1, "keyID": "fixture", "payload": base64.b64encode(data).decode(),
                                    "signature": base64.b64encode(sig).decode()}))
        return path

    def test_real_signature_and_package_verification_on_five_platforms(self):
        for platform in rc.CLIENT_TARGETS:
            with self.subTest(platform=platform):
                path = self.manifest(platform)
                info = rc.inspect_manifest(platform, path, REPOSITORY, inventory(), self.config)
                self.assertEqual(info["tag"], "v0.8.5")
                self.assertEqual(info["build"], 273)
                forged = json.loads(path.read_bytes())
                forged["signature"] = base64.b64encode(bytes(64)).decode()
                path.write_text(json.dumps(forged))
                with self.assertRaisesRegex(ValueError, "signature"):
                    rc.inspect_manifest(platform, path, REPOSITORY, inventory(), self.config)

    def test_signed_preview_identity_is_not_a_production_manifest(self):
        for platform, field in (("macos", "bundleIdentifier"), ("ios", "bundleIdentifier"),
                                ("windows", "appId"), ("android", "packageName")):
            with self.subTest(platform=platform):
                path = self.manifest(platform, **{field: "local.quietdesk.preview"})
                with self.assertRaisesRegex(ValueError, field):
                    rc.inspect_manifest(platform, path, REPOSITORY, inventory(), self.config)

    def test_rejects_cross_platform_or_wrong_origin_and_changed_assets(self):
        path = self.manifest("ios")
        with self.assertRaisesRegex(ValueError, "signature"):
            rc.inspect_manifest("windows", path, REPOSITORY, inventory(), self.config)
        with self.assertRaisesRegex(ValueError, "repository"):
            rc.inspect_manifest("ios", path, "other/QuietDesk", inventory(), self.config)
        with self.assertRaisesRegex(ValueError, "stable package"):
            rc.inspect_manifest("ios", path, REPOSITORY, inventory("v0.8.6"), self.config)
        for key, value in [("size", 500), ("digest", "sha256:" + "b" * 64)]:
            releases = inventory()
            releases["v0.8.5"]["QuietDesk-0.8.5-iOS-unsigned.ipa"][key] = value
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "Inconsistent"):
                rc.inspect_manifest("ios", path, REPOSITORY, releases, self.config)

    def test_notes_resolve_multi_hop_origins_and_skip_prerelease_packages(self):
        path = self.root / "releases.json"
        path.write_text(json.dumps([release("v0.8.5"), release("v0.8.6", ["android"]),
                                    release("v0.8.7", prerelease=True), release("v0.8.8", ["relay"])]))
        args = dict(version="0.8.9", tag="v0.8.9", repository=REPOSITORY, built_targets=["ios"],
                    previous_tag="v0.8.8", releases_json_path=path)
        notes = rc.render_release_notes(**args, existing_notes="Changes\n")
        self.assertIn("| iOS | 本次更新 |", notes)
        for target, tag in [("Linux", "v0.8.5"), ("macOS", "v0.8.5"), ("Android", "v0.8.6"), ("Relay", "v0.8.8")]:
            self.assertIn(f"| {target} | 未改动（沿用） | [{tag}](https://github.com/{REPOSITORY}/releases/tag/{tag})", notes)
        self.assertEqual(rc.render_release_notes(**args, existing_notes=notes), notes)
        self.assertEqual(rc.strip_existing_scope_block(notes), "Changes")

    def test_stable_package_cli_uses_only_actual_stable_mac_build(self):
        path = self.root / "releases.json"
        command = [sys.executable, str(SCRIPT), "stable-package", "--releases-json", path, "--platform", "macos"]
        path.write_text("[]")
        self.assertEqual(subprocess.check_output(command, text=True).strip(), "")
        path.write_text(json.dumps([release("v0.8.5"), release("v0.8.6", ["relay"]),
                                    release("v0.8.7", prerelease=True), release("v0.8.8", draft=True)]))
        self.assertEqual(subprocess.check_output(command, text=True).strip(), "v0.8.5")

    def test_draft_retry_regenerates_scope_and_notice_only_once(self):
        notice = (ROOT / "docs/upgrade-notice.md").read_text().strip()
        args = ("0.8.5", "v0.8.5", REPOSITORY, list(rc.TARGETS))
        original = rc.render_release_notes(*args, existing_notes="Changes\n")
        draft = (original + "\n" + notice + "\n" + notice + "\n").replace("\n", "\r\n")
        self.assertEqual(rc.render_release_notes(*args, existing_notes=draft), original)
        stripped = subprocess.check_output([sys.executable, str(SCRIPT), "strip-notes"], input=draft, text=True)
        self.assertEqual(stripped, "Changes\n")

    def test_missing_linux_deb_fails_closed(self):
        path = self.root / "releases.json"
        path.write_text(json.dumps([release("v0.8.5", ["ios"]), release("v0.8.6", prerelease=True)]))
        with self.assertRaisesRegex(ValueError, "linux"):
            rc.render_release_notes("0.8.7", "v0.8.7", REPOSITORY, list(rc.ALL_TARGETS - {"linux"}),
                                    previous_tag="v0.8.5", releases_json_path=path)

    def test_full_rollout_rejects_out_of_range_versions_and_unknown_fields(self):
        import runpy
        validate = runpy.run_path(str(ROOT / "scripts/check-rollout.py"))["validate_full_rollout"]
        target = dict(version="0.8.5", build=273, manifestSHA256="f" * 64)
        fallback = dict(target, version="0.7.1", build=272)
        policy = dict(schema=1, channel="stable", platform="android", candidate=target, fallback=fallback,
                      paused=False, percent=100, blocked=[], sequence=7, issuedAt=10, expiresAt=100)

        def check(**overrides):
            value = {**policy, **overrides}
            validate(value, "android", value["candidate"]["version"], 273, "sha256:" + "f"*64, 90)

        check(blocked=["2147483647.0.0"])
        for change in [dict(blocked=["0.2147483648.1"]), dict(candidate=dict(target, version="2147483648.0.0")),
                       dict(fallback=dict(fallback, version="0.7.2147483648")), dict(preview=True),
                       dict(candidate=dict(target, url="other")), dict(fallback=dict(fallback, extra=0))]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                check(**change)

    def test_offline_transition_and_full_release_require_every_platform(self):
        import candidate
        import runpy
        gate = runpy.run_path(str(ROOT / "scripts/check-rollout.py"))
        folder = self.root / "attachments"
        folder.mkdir()
        policies = self.root / "stable"
        policies.mkdir()
        listing = self.root / "history.json"
        env = dict(GITHUB_SHA="c"*40, RELEASE_TAG="v0.8.5", PREVIOUS_TAG="", RELEASE_BUILD="273",
                   BUILT_TARGETS=",".join(rc.TARGETS))
        for names in PACKAGES.values():
            for name in names:
                (folder / name.replace("@", "0.8.5")).write_bytes(bytes(1234))
        for platform in rc.CLIENT_TARGETS:
            path = self.manifest(platform, hashlib.sha256(bytes(1234)).hexdigest())
            path.rename(folder / path.name)
        index = folder / candidate.INDEX

        def inventory_files():
            inputs = [f for f in folder.iterdir() if f != index]
            record = candidate.inventory(inputs, env)
            index.write_text(json.dumps(record))
            return dict(tag_name=record["tag"], draft=False, prerelease=True,
                        assets=[dict(name=f.name, size=f.stat().st_size, digest=candidate.digest(f))
                                for f in folder.iterdir()])

        def issue(platform, **kwargs):
            name = rc.CLIENT_MANIFEST_NAMES[platform]
            target = dict(version="0.8.5", build=273, manifestSHA256=candidate.digest(folder / name)[7:])
            policy = dict(schema=1, channel="stable", platform=platform, candidate=target,
                          paused=False, percent=100, blocked=[], sequence=7, issuedAt=10, expiresAt=100)
            payload = json.dumps({**policy, **kwargs}).encode()
            message = self.root / "message"
            message.write_bytes(b"QuietDesk-rollout-policy-v1\n" + payload)
            sig = subprocess.check_output([rc.openssl(), "pkeyutl", "-sign", "-rawin", "-inkey", self.secret, "-in", message])
            (policies / (platform + ".json")).write_text(json.dumps(
                dict(format=1, keyID="fixture", payload=base64.b64encode(payload).decode(),
                     signature=base64.b64encode(sig).decode())))

        def review(stage="transition"):
            return gate["review"](folder, policies, listing, candidate.digest(index), stage, self.config, 90)

        first = inventory_files()
        listing.write_text(json.dumps([first]))
        for platform in rc.CLIENT_TARGETS:
            issue(platform)
        self.assertEqual(len(review()["platforms"]), 5)
        with self.assertRaises(ValueError):
            review("stable")
        for change in [dict(percent=5), dict(percent=25), dict(paused=True), dict(channel="beta"),
                       dict(blocked=["0.8.5"]), dict(sequence=0), dict(expiresAt=90),
                       dict(candidate=dict(version="0.8.5", build=273, manifestSHA256="0"*64))]:
            with self.subTest(change=change):
                issue("android", **change)
                with self.assertRaises(ValueError):
                    review()
        issue("android")
        android = policies / "android.json"
        android.write_text(json.dumps(dict(json.loads(android.read_bytes()), unexpected=True)))
        with self.assertRaises(ValueError):
            review()
        issue("android")
        first["prerelease"] = False
        for f in folder.iterdir():
            if f.suffix not in (".json",):
                f.unlink()
        (folder / "QuietDesk-Relay-0.8.6-linux-arm64.tar.gz").write_bytes(b"synthetic")
        env.update(RELEASE_TAG="v0.8.6", PREVIOUS_TAG="v0.8.5", RELEASE_BUILD="274", BUILT_TARGETS="relay")
        listing.write_text(json.dumps([first, inventory_files()]))
        self.assertEqual(review("stable")["platforms"]["android"]["version"], "0.8.5")
        with self.assertRaises(ValueError):
            review()
        (folder / rc.CLIENT_MANIFEST_NAMES["windows"]).write_bytes(b"altered")
        with self.assertRaises(ValueError):
            review("stable")

if __name__ == "__main__":
    unittest.main()
