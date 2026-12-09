import base64
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/configure-update-feed.py"
spec = importlib.util.spec_from_file_location("configure_update_feed", SCRIPT)
configuration_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(configuration_module)


class UpdateBuildConfigurationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.config = self.root / "feed.json"
        self.key = {"id": "test", "key": base64.b64encode(bytes(range(32))).decode()}
        self.feed = "https://github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json"
        self.config.write_text(json.dumps({"feedURL": self.feed, "publicKeys": [self.key]}))

    def tearDown(self):
        self.temporary.cleanup()

    def read(self, bundle="local.quietdesk.app", environment=None):
        return configuration_module.configuration(self.config, bundle, environment or {})

    def test_production_uses_checked_in_source(self):
        self.assertEqual(self.read(), {"feedURL": self.feed, "publicKeys": [self.key]})

    def test_preview_defaults_to_disabled(self):
        self.assertEqual(self.read("local.quietdesk.checks.updater"), {"feedURL": "", "publicKeys": []})

    def test_preview_loopback_requires_explicit_keys(self):
        environment = {"QUIETDESK_UPDATE_FEED_URL": "http://127.0.0.1:9876/update.json", "QUIETDESK_UPDATE_PUBLIC_KEYS": json.dumps([self.key])}
        self.assertEqual(self.read("local.quietdesk.checks.updater", environment)["publicKeys"], [self.key])
        for name in environment:
            with self.assertRaisesRegex(ValueError, "non-production"):
                self.read(environment={name: environment[name]})

    def test_empty_overrides_disable_preview(self):
        self.assertEqual(self.read("local.quietdesk.checks.updater", {"QUIETDESK_UPDATE_FEED_URL": "", "QUIETDESK_UPDATE_PUBLIC_KEYS": ""}), {"feedURL": "", "publicKeys": []})

    def test_rejects_untrusted_sources_and_malformed_keys(self):
        for feed in ("http://github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json", "https://example.com/update.json", "https://user@github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json", "https://@github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json", self.feed + "?token=value"):
            self.config.write_text(json.dumps({"feedURL": feed, "publicKeys": [self.key]}))
            with self.assertRaises(ValueError):
                self.read()
        for keys in ([self.key, self.key], [{"id": "test", "key": "bad"}], [{"id": 4, "key": self.key["key"]}]):
            self.config.write_text(json.dumps({"feedURL": self.feed, "publicKeys": keys}))
            with self.assertRaises(ValueError):
                self.read()

    def test_inserts_valid_plist_without_xml_interpolation(self):
        plist = self.root / "Info.plist"
        plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.quietdesk.app"}))
        environment = {name: value for name, value in os.environ.items() if not name.startswith("QUIETDESK_UPDATE_") and name != "QUIETDESK_BUNDLE_IDENTIFIER"}
        subprocess.run(["python3", str(SCRIPT), "--config", str(self.config), "--plist", str(plist)], env=environment, check=True, capture_output=True)
        value = plistlib.loads(plist.read_bytes())
        self.assertEqual(value["QuietDeskUpdateFeedURL"], self.feed)
        self.assertEqual(value["QuietDeskUpdatePublicKeys"], [self.key])
        subprocess.run(["plutil", "-lint", str(plist)], check=True, capture_output=True)


class UpdateReleaseWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.workflow = (ROOT / ".github/workflows/release.yml").read_text()
        jobs = self.workflow.split("\njobs:\n", 1)[1]
        self.jobs = dict(re.findall(r"(?ms)^  ([\w-]+):\n(.*?)(?=^  \S|\Z)", jobs))

    def test_windows_portable_prefers_its_selected_runner_and_falls_back_to_hosted_intel(self):
        self.assertIn("runs-on: ${{ fromJSON(needs.select-macos.outputs.routes || '{}').windows-portable || 'macos-26-intel' }}",
                      self.jobs["windows-portable"])

    def test_hosted_apple_packaging_jobs_use_separate_pools_and_switch_on_retry(self):
        for job, first, retry in (("macos-package", "macos-26-intel", "macos-26"),
                                  ("ios-package", "macos-26", "macos-26-intel")):
            with self.subTest(job=job):
                self.assertIn(f".{job} || (github.run_attempt == '1' && '{first}' || '{retry}')", self.jobs[job])

    def test_android_falls_back_to_ubuntu_and_installs_its_pinned_sdk_before_signing(self):
        android = self.jobs["android-package"]
        self.assertIn("runs-on: ${{ fromJSON(needs.select-macos.outputs.routes || '{}').android-package || 'ubuntu-24.04' }}", android)
        setup, signing = android.split("name: Build and sign Android APKs")
        self.assertIn("'ndk;27.2.12479018'", setup)
        self.assertNotIn("secrets.QUIETDESK_ANDROID_KEYSTORE", setup)
        self.assertIn("secrets.QUIETDESK_ANDROID_KEYSTORE_BASE64", signing)

    def test_macos_checks_run_independently_and_gate_publishing(self):
        checks = self.jobs["macos-checks"]
        release = self.jobs["release"]
        self.assertRegex(checks, r"(?m)^    needs: \[release-version, select-macos\]$")
        self.assertIn("!cancelled() && github.ref == 'refs/heads/main'", checks)
        self.assertIn("needs.release-version.result == 'success' && needs.release-version.outputs.macos == 'true'", checks)
        self.assertNotIn("secrets.", checks)
        self.assertNotIn("continue-on-error:", checks)
        self.assertIn("ref: ${{ github.sha }}", checks)
        self.assertIn("run: ./scripts/run-all-checks.sh", checks)
        self.assertNotIn("run: ./scripts/run-all-checks.sh", release)
        dependencies = re.search(r"(?m)^    needs: \[([^\]]+)\]$", release)
        self.assertIsNotNone(dependencies)
        self.assertCountEqual(
            [job.strip() for job in dependencies.group(1).split(",")],
            ["release-version", "relay-docker", "account-server", "linux-packages", "linux-client", "windows-installer",
             "macos-checks", "macos-package", "ios-package", "android-package", "select-publish"],
        )
        self.assertIn("github.ref == 'refs/heads/main'", release)
        self.assertIn("!cancelled()", release)
        self.assertIn("needs.release-version.result == 'success'", release)
        self.assertIn("needs.release-version.outputs.any_release == 'true'", release)
        for job_name, output_name in (
            ("relay-docker", "relay"),
            ("account-server", "server"),
            ("windows-installer", "windows"),
            ("macos-checks", "macos"),
            ("macos-package", "macos"),
            ("ios-package", "ios"),
            ("android-package", "android"),
        ):
            with self.subTest(job=job_name):
                self.assertIn(
                    f"(needs.{job_name}.result == 'success' || (needs.release-version.outputs.{output_name} != 'true' && needs.{job_name}.result == 'skipped'))",
                    release,
                )

    def test_preflight_runs_before_any_release_side_effect(self):
        value = self.jobs["release"]
        self.assertLess(value.index("name: Preflight update signing"), value.index("git tag -a"))
        self.assertLess(value.index("name: Carry forward unchanged update manifests"), value.index("name: Create draft release and upload packages"))
        self.assertIn("scripts/release-changes.py validate-carried-manifest", value)
        self.assertIn("echo 'skip=true'", value)
        self.assertIn("if: steps.draft.outputs.skip != 'true' &&", value)
        self.assertLess(value.index('"$tool" verify'), value.index("name: Publish verified release"))
        self.assertLess(value.index('"$tool" verify-windows'), value.index("name: Publish verified release"))
        saved = value[value.index("name: Save packages"):value.index("name: Publish verified release")]
        self.assertIn("ACTIONS_ARTIFACT_UPLOAD_CONCURRENCY: '1'", saved)
        self.assertIn("dist/QuietDesk-update.json", saved)
        self.assertIn("dist/QuietDesk-windows-update.json", saved)
        self.assertIn("outputs/windows/*-Setup.exe", saved)
        publish = value[value.index("name: Publish verified release"):]
        self.assertNotIn("QUIETDESK_UPDATE_SIGNING_KEY", publish)
        self.assertIn("dist/QuietDesk-windows-update.json", publish)
        self.assertIn("scripts/release-changes.py render-notes", publish)
        self.assertLess(publish.index("gh release upload"), publish.index("--draft=false"))
        self.assertLess(publish.index("scripts/release-changes.py render-notes"), publish.index("--draft=false"))

    def test_mobile_builds_use_the_shared_release_version(self):
        self.assertEqual(self.workflow.count("scripts/version.py next"), 1)
        self.assertIn("scripts/version.py next", self.jobs["release-version"])
        self.assertIn("scripts/release-changes.py detect", self.jobs["release-version"])

        for job, target, command in (("ios-package", "ios", "build-ios.sh ipa"), ("android-package", "android", "build-android.sh all")):
            with self.subTest(job=job):
                value = self.jobs[job]
                self.assertIn("github.ref == 'refs/heads/main'", value)
                self.assertIn(f"needs.release-version.result == 'success' && needs.release-version.outputs.{target} == 'true'", value)
                self.assertIn("QUIETDESK_VERSION: ${{ needs.release-version.outputs.version }}", value)
                self.assertIn("QUIETDESK_BUILD_NUMBER: ${{ needs.release-version.outputs.build }}", value)
                self.assertIn(f"./scripts/{command}", value)
        self.assertNotIn("secrets.", self.jobs["ios-package"])
        self.assertIn("secrets.QUIETDESK_ANDROID_KEYSTORE_BASE64", self.jobs["android-package"])
        self.assertIn("secrets.QUIETDESK_ANDROID_KEYSTORE_PASS", self.jobs["android-package"])
        self.assertNotIn("QUIETDESK_ANDROID_KEYSTORE", self.jobs["release"])

    def test_mobile_assets_and_update_manifests_gate_publication(self):
        release = self.jobs["release"]
        download = release[release.index("name: Download verified mobile packages"):release.index("name: Create draft release and upload packages")]
        draft = release[release.index("name: Create draft release and upload packages"):release.index("name: Sign update manifest")]
        signing = release[release.index("name: Sign update manifest"):release.index("name: Save packages")]
        publish = release[release.index("name: Publish verified release"):]

        for directory, platform in (("ios", "iOS"), ("android", "Android")):
            with self.subTest(platform=platform):
                self.assertIn(f"outputs/{directory}", download)
                self.assertRegex(download, rf'shasum -a 256 -c "SHA256SUMS-[^"\n]+-{platform}\.txt"')
                self.assertIn(f"-{platform}.txt", draft)
                self.assertIn(f'"$tool" sign-{directory}', signing)
                self.assertIn(f'"$tool" verify-{directory}', signing)
                self.assertIn(f"QuietDesk-{directory}-update.json", publish.split("--draft=false", 1)[0])
        for package in ("-iOS-unsigned.ipa", "-Android-arm64-v8a.apk", "-Android-universal.apk"):
            self.assertIn(package, draft)

    def test_release_never_sets_test_source_overrides(self):
        value = self.workflow
        self.assertNotIn("QUIETDESK_UPDATE_FEED_URL:", value)
        self.assertNotIn("QUIETDESK_UPDATE_PUBLIC_KEYS:", value)
        self.assertNotIn("QUIETDESK_BUNDLE_IDENTIFIER:", value)
        self.assertNotIn("QUIETDESK_WINDOWS_UPDATE_FEED_URL:", value)
        self.assertNotIn("QUIETDESK_WINDOWS_APP_ID:", value)

    def test_ci_preview_uses_only_a_temporary_signing_key(self):
        preview = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertEqual(re.findall(r"secrets\.QUIETDESK_\w+", preview), ["secrets.QUIETDESK_RUNNER_READ_TOKEN"])
        key_file = '"$RUNNER_TEMP/quietdesk-update-test-key"'
        self.assertIn(f"generate-key --out {key_file}", preview)
        self.assertIn(f"cat {key_file}", preview)
        self.assertIn(f"if: always()\n        run: rm -f {key_file}", preview)

    def test_code_signing_keychain_lifecycle_and_secret_scoping(self):
        value = self.jobs["macos-package"]
        self.assertRegex(value, r"(?m)^    needs: \[release-version, select-macos\]$")
        self.assertIn("ref: ${{ github.sha }}", value)
        self.assertLess(value.index("name: Preflight code signing"), value.index("name: Import code signing certificate"))
        self.assertLess(value.index("name: Import code signing certificate"), value.index("name: Build Universal application"))
        self.assertLess(value.index("name: Package DMG, ZIP and source"), value.index("name: Remove temporary code signing keychain"))
        cleanup_section = value[value.index("name: Remove temporary code signing keychain"):value.index("name: Upload macOS packages")]
        self.assertIn("if: always()", cleanup_section)
        self.assertNotIn("secrets.QUIETDESK_CODESIGN_", self.jobs["release"])
        self.assertNotIn("secrets.QUIETDESK_UPDATE_SIGNING_KEY", value)

    def test_macos_build_metadata_is_verified_before_creating_the_draft(self):
        package = self.jobs["macos-package"]
        release = self.jobs["release"]
        self.assertIn("QUIETDESK_VERSION: ${{ needs.release-version.outputs.version }}", package)
        self.assertIn("QUIETDESK_BUILD_NUMBER: ${{ needs.release-version.outputs.build }}", package)
        self.assertIn("name: QuietDesk-macOS-Packages-${{ needs.release-version.outputs.version }}", package)
        download = release[release.index("name: Download verified macOS packages"):release.index("name: Create draft release and upload packages")]
        self.assertIn('gh run download "$GITHUB_RUN_ID"', download)
        self.assertIn('--name "QuietDesk-macOS-Packages-$RELEASE_VERSION"', download)
        self.assertLess(download.index("shasum -a 256 -c"), download.index("unzip -p"))
        for key in ("CFBundleShortVersionString", "CFBundleVersion", "QuietDeskBuildRevision"):
            self.assertIn(key, download)
        self.assertIn('metadata="$RUNNER_TEMP/quietdesk-macos-metadata"', download)
        signing = release[release.index("name: Sign update manifest"):release.index("name: Save packages")]
        self.assertIn('sign --app "$RUNNER_TEMP/quietdesk-macos-metadata"', signing)
        self.assertIn('verify --app "$RUNNER_TEMP/quietdesk-macos-metadata"', signing)

    def test_linux_package_build_gates_selected_releases(self):
        package = self.jobs["linux-packages"]
        release = self.jobs["release"]
        self.assertRegex(package, r"(?m)^    needs: release-version$")
        self.assertIn("runs-on: ubuntu-24.04", package)
        self.assertIn("outputs.server == 'true' && 'server/go.mod' || 'relay/go.mod'", package)
        self.assertNotIn("GOTOOLCHAIN:", package)
        self.assertIn("needs.linux-packages.result == 'success'", release)
        self.assertIn(
            "needs.release-version.outputs.relay != 'true' && needs.release-version.outputs.server != 'true' && needs.linux-packages.result == 'skipped'",
            release,
        )
        self.assertRegex(release, r"(?m)outputs\.any_client == 'true'\s+&& \(github\.run_attempt == '1' && \(fromJSON\([^\n]+\)\.release \|\| 'macos-26'\) \|\| 'macos-26-intel'\)\s+\|\| 'ubuntu-24\.04'")
        download = release[release.index("name: Download verified Linux packages"):release.index("name: Download verified macOS packages")]
        version = "${{ needs.release-version.outputs.version }}"
        for target, artifact in (("relay", "QuietDesk-Relay-Packages"), ("server", "QuietDesk-Server")):
            with self.subTest(target=target):
                self.assertIn(f"name: {artifact}-{version}", package)
                self.assertIn(f'--name "{artifact}-$RELEASE_VERSION" --dir outputs/{target}', download)
                self.assertIn(f"cd outputs/{target} && shasum -a 256 -c", download)

    def test_linux_desktop_client_is_built_for_both_architectures_and_gates_the_release(self):
        client = self.jobs["linux-client"]
        release = self.jobs["release"]
        self.assertIn("needs.release-version.outputs.linux == 'true'", client)
        for architecture, runner in (("amd64", "ubuntu-24.04"), ("arm64", "ubuntu-24.04-arm")):
            self.assertRegex(client, rf"architecture: {architecture}\n\s+runner: {runner}\n")
        self.assertIn("QUIETDESK_VERSION: ${{ needs.release-version.outputs.version }}", client)
        self.assertIn("QUIETDESK_BUILD_NUMBER: ${{ needs.release-version.outputs.build }}", client)
        self.assertIn("./scripts/build-linux-client.sh ${{ matrix.architecture }}", client)
        self.assertIn(
            "needs.linux-client.result == 'success' || (needs.release-version.outputs.linux != 'true' && needs.linux-client.result == 'skipped')",
            release,
        )
        download = release[release.index("name: Download verified Linux desktop client packages"):release.index("name: Download verified macOS packages")]
        self.assertIn('--name "QuietDesk-Linux-Client-$RELEASE_VERSION-$architecture" --dir outputs/linux-client', download)
        self.assertIn("cd outputs/linux-client && shasum -a 256 -c", download)
        draft = release[release.index("gh release create"):release.index("name: Upload Linux account service packages to draft release")]
        self.assertIn('"outputs/linux-client/quietdesk-client_${RELEASE_VERSION}-${RELEASE_BUILD}_$architecture.deb"', draft)

    def test_release_cancels_in_progress_runs_and_cleans_up_unpublished_drafts(self):
        header = self.workflow.split("\njobs:\n", 1)[0]
        self.assertRegex(header, r"(?ms)^concurrency:\n  group: quietdesk-release\n  cancel-in-progress: true$")
        release = self.jobs["release"]
        cleanup = release[release.index("name: Clean up unpublished draft release on cancellation"):]
        self.assertIn("if: cancelled() && steps.draft.outputs.skip != 'true'", cleanup)
        self.assertIn('grep -Fxq "Workflow-Run: $GITHUB_RUN_ID"', cleanup)
        self.assertIn('if [[ "$is_draft" == "true" ]]; then', cleanup)
        self.assertIn('gh release delete "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --yes --cleanup-tag', cleanup)
        self.assertIn('gh api -X DELETE "repos/$GITHUB_REPOSITORY/git/refs/tags/$RELEASE_TAG"', cleanup)


class CICodeSigningScriptTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def make_p12(self, password="synthetic-pass-secret", include_key=True):
        conf = self.root / "cert.conf"
        conf.write_text(
            "[req]\ndefault_bits=2048\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
            "[dn]\nCN=QuietDesk Test Code Signing\n"
            "[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:FALSE\n"
        )
        key = self.root / "test.key"
        crt = self.root / "test.crt"
        p12 = self.root / "test.p12"
        subprocess.run(
            ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", str(key), "-out", str(crt), "-days", "2", "-config", str(conf)],
            check=True, capture_output=True
        )
        fp = subprocess.check_output(
            ["/usr/bin/openssl", "x509", "-in", str(crt), "-noout", "-fingerprint", "-sha1"],
            text=True
        ).split("=", 1)[1].replace(":", "").strip()
        cmd = ["/usr/bin/openssl", "pkcs12", "-export", "-out", str(p12), "-in", str(crt), "-passout", f"pass:{password}"]
        if include_key:
            cmd.extend(["-inkey", str(key)])
        else:
            cmd.append("-nokeys")
        subprocess.run(cmd, check=True, capture_output=True)
        return base64.b64encode(p12.read_bytes()).decode(), crt, key, fp

    def test_preflight_allows_missing_secret_and_validates_configured_p12(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        empty_env = {**os.environ, "QUIETDESK_CODESIGN_P12_BASE64": "", "RUNNER_TEMP": str(self.root)}
        empty_res = subprocess.run(["bash", str(script), "--preflight"], env=empty_env, capture_output=True, text=True)
        self.assertEqual(empty_res.returncode, 0)
        self.assertIn("ad-hoc", empty_res.stdout)

        b64, _, _, sha1 = self.make_p12(password="s3cr3t-pass-99")
        valid_env = {
            **os.environ,
            "QUIETDESK_CODESIGN_P12_BASE64": b64,
            "QUIETDESK_CODESIGN_P12_PASSWORD": "s3cr3t-pass-99",
            "QUIETDESK_SIGNING_LEAF_SHA1": sha1.lower(),
            "RUNNER_TEMP": str(self.root),
        }
        valid_res = subprocess.run(["bash", str(script), "--preflight"], env=valid_env, capture_output=True, text=True)
        self.assertEqual(valid_res.returncode, 0, valid_res.stderr)
        self.assertIn(sha1.upper(), valid_res.stdout)
        self.assertNotIn("s3cr3t-pass-99", valid_res.stdout + valid_res.stderr)

        wrong_pass_env = {**valid_env, "QUIETDESK_CODESIGN_P12_PASSWORD": "wrong-password-value"}
        wrong_res = subprocess.run(["bash", str(script), "--preflight"], env=wrong_pass_env, capture_output=True, text=True)
        self.assertNotEqual(wrong_res.returncode, 0)
        self.assertNotIn("wrong-password-value", wrong_res.stdout + wrong_res.stderr)
        self.assertNotIn(b64[:32], wrong_res.stdout + wrong_res.stderr)

        wrong_pin_env = {**valid_env, "QUIETDESK_SIGNING_LEAF_SHA1": "0" * 40}
        pin_res = subprocess.run(["bash", str(script), "--preflight"], env=wrong_pin_env, capture_output=True, text=True)
        self.assertNotEqual(pin_res.returncode, 0)

    def test_developer_id_import_rejects_fixture_before_touching_keychain(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        b64, _, _, sha1 = self.make_p12(password="fixture-password")
        result = subprocess.run(["bash", str(script), "--developer-id"], env={
            **os.environ,
            "QUIETDESK_CODESIGN_P12_BASE64": b64,
            "QUIETDESK_CODESIGN_P12_PASSWORD": "fixture-password",
            "QUIETDESK_SIGNING_LEAF_SHA1": sha1,
            "RUNNER_TEMP": str(self.root),
        }, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CA-issued identity", result.stderr)

    def test_self_hosted_import_uses_no_system_trust_changes(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        b64, _, _, sha1 = self.make_p12(password="fixture-password")
        commands = self.root / "commands"
        commands.mkdir()
        stubs = {
            "security": (
                '#!/bin/bash\n'
                'case "$1" in\n'
                '  list-keychains) printf \'"%s"\\n\' "$RUNNER_TEMP/login.keychain-db" ;;\n'
                '  find-identity) printf \'  1) %s "Fixture identity"\\n\' "$QUIETDESK_SIGNING_LEAF_SHA1" ;;\n'
                'esac\n'
            ),
            "sudo": "#!/bin/bash\nexit 17\n",
        }
        for name, source in stubs.items():
            command = commands / name
            command.write_text(source)
            command.chmod(0o700)
        result = subprocess.run(["/bin/bash", str(script)], env={
            **os.environ,
            "PATH": f"{commands}:{os.environ['PATH']}",
            "QUIETDESK_CODESIGN_P12_BASE64": b64,
            "QUIETDESK_CODESIGN_P12_PASSWORD": "fixture-password",
            "QUIETDESK_SIGNING_LEAF_SHA1": sha1,
            "GITHUB_ACTIONS": "true",
            "GITHUB_ENV": str(self.root / "github-env"),
            "RUNNER_ENVIRONMENT": "self-hosted",
            "RUNNER_TEMP": str(self.root),
        }, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"SIGNING_IDENTITY={sha1}", (self.root / "github-env").read_text())

    def test_export_and_trust_scripts_enforce_repo_and_private_key_guards(self):
        export_script = ROOT / "scripts/export-ci-cert.sh"
        inside_repo = ROOT / "dist/forbidden-secrets"
        res = subprocess.run(["bash", str(export_script), "--out-dir", str(inside_repo)], capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Git 仓库", res.stderr)

        _, crt, key, _ = self.make_p12()
        combined = self.root / "combined-with-key.pem"
        combined.write_text(crt.read_text() + "\n" + key.read_text())
        trust_script = ROOT / "scripts/trust-cert.sh"
        trust_res = subprocess.run(["bash", str(trust_script), str(combined)], capture_output=True, text=True)
        self.assertNotEqual(trust_res.returncode, 0)
        self.assertIn("私钥", trust_res.stderr)


if __name__ == "__main__":
    unittest.main()
