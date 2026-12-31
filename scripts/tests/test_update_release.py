import base64
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import ssl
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


class CICodeSigningScriptTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.calls = self.root / "keychain-calls"
        self.calls.touch()
        # Record only the operation, never the passwords passed to security.
        security = self.root / "security"
        security.write_text("""#!/bin/bash
calls="$RUNNER_TEMP/keychain-calls"
echo "$1" >> "$calls"
if [[ "$1" == "$FAIL_OPERATION" ]]; then exit 17; fi
case "$1" in
    list-keychains)
        if [[ $# -eq 3 ]]; then
            if [[ "$EMPTY_LIST" != 1 ]]; then
                echo '    "fixture login.keychain-db"'
                echo '    "other.keychain-db"'
            fi
        elif [[ $# -eq 6 && "$4" == -s && "$5" == "fixture login.keychain-db" && "$6" == "other.keychain-db" ]]; then
            echo restored >> "$calls"
        fi ;;
    delete-keychain)
        if [[ "$2" == "$RUNNER_TEMP"/quietdesk-ci-signing.*/quietdesk-signing.keychain-db ]]; then
            echo removed >> "$calls"
        fi ;;
esac
""")
        security.chmod(0o700)
        self.environment = {
            **os.environ,
            "PATH": f"{self.root}:{os.environ['PATH']}",
            "RUNNER_TEMP": str(self.root),
            "RUNNER_ENVIRONMENT": "self-hosted",
            "FAIL_OPERATION": "",
        }

    def tearDown(self):
        self.temporary.cleanup()

    def make_p12(self, password="synthetic-pass-secret", include_key=True, purpose="codeSigning"):
        conf = self.root / "cert.conf"
        conf.write_text(
            "[req]\ndefault_bits=2048\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
            "[dn]\nCN=QuietDesk Test Code Signing\n"
            f"[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,{purpose}\nbasicConstraints=critical,CA:FALSE\n"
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

    def test_candidate_preflight_requires_pinned_self_signed_code_signing_identity(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        environment = {**self.environment, "RUNNER_ENVIRONMENT": "github-hosted",
                       "QUIETDESK_REQUIRE_SELF_SIGNED": "1", "QUIETDESK_CODESIGN_P12_PASSWORD": "fixture"}
        def check(**changes):
            return subprocess.run(["bash", script, "--preflight"], env={**environment, **changes},
                                  capture_output=True, text=True)
        for purpose in ("serverAuth", "codeSigning"):
            b64, _, _, pin = self.make_p12(password="fixture", purpose=purpose)
            environment.update(QUIETDESK_CODESIGN_P12_BASE64=b64, QUIETDESK_SIGNING_LEAF_SHA1=pin)
            result = check()
            self.assertEqual(result.returncode == 0, purpose == "codeSigning", result.stderr)
        for change in (dict(QUIETDESK_CODESIGN_P12_BASE64="", QUIETDESK_CODESIGN_P12_PASSWORD=""),
                       dict(QUIETDESK_SIGNING_LEAF_SHA1=""), dict(QUIETDESK_SIGNING_LEAF_SHA1="0"*40),
                       dict(QUIETDESK_ADHOC_SIGNING="1")):
            with self.subTest(change=change):
                self.assertNotEqual(check(**change).returncode, 0)
        self.assertEqual(self.calls.read_text(), "")
        self.assertEqual(list(self.root.glob("quietdesk-ci-signing.*")), [])

    def test_candidate_preinstalled_identity_is_read_only_and_requires_valid_self_signature(self):
        import hashlib
        _, cert, _, pin = self.make_p12()
        script = ROOT / "scripts/import-ci-cert.sh"
        env_file = self.root / "github-env"
        security = self.root / "security"
        security.write_text("""#!/bin/bash
echo "$1" >> "$RUNNER_TEMP/keychain-calls"
case "$1" in
    find-identity) printf '  1) %s "Fixture identity"\\n' "$QUIETDESK_SIGNING_LEAF_SHA1" ;;
    find-certificate) cat "$RUNNER_TEMP/test.crt" ;;
    *) exit 17 ;;
esac
""")
        env = {**self.environment, "QUIETDESK_REQUIRE_SELF_SIGNED": "1", "GITHUB_ENV": str(env_file),
               "QUIETDESK_CODESIGN_P12_BASE64": "", "QUIETDESK_CODESIGN_P12_PASSWORD": "",
               "QUIETDESK_SIGNING_LEAF_SHA1": pin}
        def run(*args):
            return subprocess.run(["bash", script, *args], env=env, capture_output=True, text=True)
        self.assertEqual(run("--preflight").returncode, 0)
        self.assertFalse(env_file.exists())
        self.assertEqual(run().returncode, 0)
        self.assertIn(f"SIGNING_IDENTITY={pin}", env_file.read_text())
        der = ssl.PEM_cert_to_DER_cert(cert.read_text())
        corrupted = der[:-1] + bytes([der[-1] ^ 1])
        cert.write_text(ssl.DER_cert_to_PEM_cert(corrupted))
        self.assertNotEqual(run("--preflight").returncode, 0)
        env["QUIETDESK_SIGNING_LEAF_SHA1"] = hashlib.sha1(corrupted).hexdigest().upper()
        self.assertNotEqual(run("--preflight").returncode, 0)
        # A pinned, usable code-signing leaf signed by another issuer is ineligible.
        issuer_key, issuer = self.root / "issuer.key", self.root / "issuer.crt"
        request = self.root / "leaf.csr"
        for args in (
            ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", issuer_key,
             "-out", issuer, "-days", "2", "-subj", "/CN=Fixture issuer"],
            ["req", "-new", "-key", self.root / "test.key", "-out", request, "-subj", "/CN=Fixture leaf"],
            ["x509", "-req", "-in", request, "-CA", issuer, "-CAkey", issuer_key, "-CAcreateserial",
             "-out", cert, "-days", "2", "-extfile", self.root / "cert.conf", "-extensions", "ext"],
        ):
            subprocess.run(["/usr/bin/openssl", *args], capture_output=True, check=True)
        env["QUIETDESK_SIGNING_LEAF_SHA1"] = hashlib.sha1(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest().upper()
        self.assertNotEqual(run("--preflight").returncode, 0)
        self.assertEqual(set(self.calls.read_text().splitlines()), {"find-identity", "find-certificate"})
        self.assertEqual(list(self.root.glob("quietdesk-ci-signing.*")), [])

    def test_check_pin_covers_candidate_and_both_helpers_on_all_architectures(self):
        tool = self.root / "codesign"
        tool.write_text('#!/bin/bash\necho "$*" >> "$RUNNER_TEMP/keychain-calls"\n')
        tool.chmod(0o700)
        env = {**self.environment, "QUIETDESK_REQUIRE_SELF_SIGNED": "1", "QUIETDESK_SIGNING_LEAF_SHA1": ""}
        cmd = ["bash", ROOT / "scripts/check-cert-pin.sh", "Test.app"]
        self.assertNotEqual(subprocess.run(cmd, env=env, capture_output=True).returncode, 0)
        self.assertEqual(self.calls.read_text(), "")
        env["QUIETDESK_SIGNING_LEAF_SHA1"] = "A"*40
        subprocess.run(cmd, env=env, check=True, capture_output=True)
        verified = [line for line in self.calls.read_text().splitlines() if line.startswith("--verify")]
        self.assertEqual({line.split()[-1] for line in verified}, {
            "Test.app", "Test.app/Contents/Helpers/QuietDeskAccountHelper", "Test.app/Contents/Helpers/QuietDeskWorkspace"})
        for line in verified:
            self.assertIn('--all-architectures', line)
            self.assertIn('certificate leaf = H"' + 'a'*40 + '"', line)

    def test_preflight_allows_missing_secret_and_validates_configured_p12(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        empty_env = {**self.environment, "QUIETDESK_CODESIGN_P12_BASE64": ""}
        empty_res = subprocess.run(["bash", str(script), "--preflight"], env=empty_env, capture_output=True, text=True)
        self.assertEqual(empty_res.returncode, 0)
        self.assertIn("ad-hoc", empty_res.stdout)

        b64, _, _, sha1 = self.make_p12(password="s3cr3t-pass-99")
        valid_env = {
            **self.environment,
            "QUIETDESK_CODESIGN_P12_BASE64": b64,
            "QUIETDESK_CODESIGN_P12_PASSWORD": "s3cr3t-pass-99",
            "QUIETDESK_SIGNING_LEAF_SHA1": sha1.lower(),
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
        self.assertEqual(self.calls.read_text().splitlines(), [])
        self.assertEqual(list(self.root.glob("quietdesk-ci-signing.*")), [])

    def test_developer_id_import_rejects_fixture_before_touching_keychain(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        b64, _, _, sha1 = self.make_p12(password="fixture-password")
        result = subprocess.run(["bash", str(script), "--developer-id"], env={
            **self.environment,
            "QUIETDESK_CODESIGN_P12_BASE64": b64,
            "QUIETDESK_CODESIGN_P12_PASSWORD": "fixture-password",
            "QUIETDESK_SIGNING_LEAF_SHA1": sha1,
        }, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CA-issued identity", result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), [])
        self.assertEqual(list(self.root.glob("quietdesk-ci-signing.*")), [])

    def test_import_only_rolls_back_a_created_keychain(self):
        script = ROOT / "scripts/import-ci-cert.sh"
        b64, _, _, sha1 = self.make_p12(password="fixture-password")
        importing = ["list-keychains", "create-keychain", "set-keychain-settings",
                     "unlock-keychain", "list-keychains", "import"]
        deleted = ["delete-keychain", "removed"]
        for failure, empty, expected in [
            ("list-keychains", False, ["list-keychains"]),
            ("create-keychain", False, ["list-keychains", "create-keychain"]),
            ("import", False, importing + ["list-keychains", "restored"] + deleted),
            ("import", True, importing + deleted),
        ]:
            with self.subTest(failure=failure, empty=empty):
                runner = self.root / f"{failure}-{empty}"
                runner.mkdir()
                result = subprocess.run(["bash", str(script)], env={
                    **self.environment,
                    "RUNNER_TEMP": str(runner),
                    "QUIETDESK_CODESIGN_P12_BASE64": b64,
                    "QUIETDESK_CODESIGN_P12_PASSWORD": "fixture-password",
                    "QUIETDESK_SIGNING_LEAF_SHA1": sha1,
                    "FAIL_OPERATION": failure,
                    "EMPTY_LIST": "1" if empty else "0",
                }, capture_output=True, text=True)
                self.assertEqual(result.returncode, 17)
                self.assertEqual((runner / "keychain-calls").read_text().splitlines(), expected)
                self.assertEqual(list(runner.glob("quietdesk-ci-signing.*")), [])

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
            "QUIETDESK_REQUIRE_SELF_SIGNED": "1",
            "QUIETDESK_SIGNING_IDENTITY": "must-not-override-pinned-identity",
            "GITHUB_ACTIONS": "true",
            "GITHUB_ENV": str(self.root / "github-env"),
            "RUNNER_ENVIRONMENT": "self-hosted",
            "RUNNER_TEMP": str(self.root),
        }, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"SIGNING_IDENTITY={sha1}", (self.root / "github-env").read_text())

    def test_export_and_trust_scripts_enforce_repo_and_private_key_guards(self):
        export_script = ROOT / "scripts/export-ci-cert.sh"
        # A source archive has no .git directory. Always supply our own
        # repository boundary and stub security even if the guard regresses.
        repo = self.root / "fixture-repo"
        (repo / ".git").mkdir(parents=True)
        inside_repo = repo / "dist/forbidden-secrets"
        environment = {**self.environment, "HOME": str(self.root),
                       "QUIETDESK_LOGIN_KEYCHAIN": str(self.root / "missing.keychain-db")}
        res = subprocess.run(["bash", str(export_script), "--out-dir", str(inside_repo)],
                             env=environment, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Git 仓库", res.stderr)
        self.assertFalse(inside_repo.exists())
        self.assertEqual(self.calls.read_text(), "")

        _, crt, key, _ = self.make_p12()
        combined = self.root / "combined-with-key.pem"
        combined.write_text(crt.read_text() + "\n" + key.read_text())
        trust_script = ROOT / "scripts/trust-cert.sh"
        trust_res = subprocess.run(["bash", str(trust_script), str(combined)],
                                   env=environment, capture_output=True, text=True)
        self.assertNotEqual(trust_res.returncode, 0)
        self.assertIn("私钥", trust_res.stderr)
        self.assertEqual(self.calls.read_text(), "")


if __name__ == "__main__":
    unittest.main()
