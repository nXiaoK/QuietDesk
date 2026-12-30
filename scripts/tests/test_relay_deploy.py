import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class RelayDeployTests(unittest.TestCase):
    def setUp(self):
        (ROOT / "work").mkdir(exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix="relay-deploy-check-", dir=ROOT / "work")
        self.root = Path(self.temporary.name)
        self.deployment = self.root / "deployment"
        self.deployment.mkdir()
        for name in ["deploy.sh", "compose.image.yaml"]:
            shutil.copy2(ROOT / "relay" / name, self.deployment / name)
        executable = self.root / "bin"
        executable.mkdir()
        docker = executable / "docker"
        docker.write_text("""#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys
arguments = sys.argv[1:]
with open(os.environ['QUIETDESK_DOCKER_TEST_LOG'], 'a') as log:
    log.write(json.dumps(arguments) + '\\n')
if os.environ.get('QUIETDESK_DOCKER_TEST_FAIL') in arguments:
    sys.exit(42)
if os.environ.get('QUIETDESK_DOCKER_TEST_TICKET_ONLY') == '1' and 'exec' in arguments:
    sys.exit(1)
if 'ps' in arguments and os.environ.get("FIXTURE_BUSY"):
    print("container")
if 'exec' in arguments and os.environ.get("FIXTURE_BUSY"):
    print('{"activeTunnels":1,"datagramSessions":0,"pendingTunnels":0}')
if 'up' in arguments:
    Path(os.environ['QUIETDESK_DOCKER_TEST_LOG'] + ".ports").write_text(os.environ.get("QUIETDESK_RELAY_PROBE_PORT", ""))
if 'run' in arguments:
    Path(os.environ['QUIETDESK_DOCKER_TEST_ARCHIVE']).write_bytes(sys.stdin.buffer.read())
""")
        docker.chmod(0o755)
        self.log = self.root / "docker.jsonl"
        self.environment = {**os.environ, "PATH": str(executable) + os.pathsep + os.environ.get("PATH", ""),
                            "QUIETDESK_DOCKER_TEST_LOG": str(self.log), "QUIETDESK_DOCKER_TEST_ARCHIVE": str(self.root / "input.tar")}

    def tearDown(self):
        self.temporary.cleanup()

    def deploy(self, *arguments, success=True, failure=None):
        environment = dict(self.environment)
        if failure:
            environment["QUIETDESK_DOCKER_TEST_FAIL"] = failure
        if "--no-access-key" in arguments:
            environment["QUIETDESK_DOCKER_TEST_TICKET_ONLY"] = "1"
        result = subprocess.run(["sh", str(self.deployment / "deploy.sh"), *arguments], env=environment, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stderr.decode())
        calls = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return result, calls

    def test_image_deployment_needs_no_sources_and_never_builds(self):
        _, calls = self.deploy("--ip", "2001:db8::10")
        self.assertFalse(any("build" in call for call in calls))
        self.assertTrue(any(call[-2:] == ["pull", "relay"] for call in calls))
        provision = next(call for call in calls if "run" in call)
        self.assertEqual(provision[-3:], ["provision", "--ip", "2001:db8::10"])
        self.assertEqual(provision[provision.index("--pull") + 1], "never")
        startup = next(call for call in calls if "up" in call)
        self.assertIn("--no-build", startup)
        self.assertIn("--wait", startup)
        self.assertEqual(startup[startup.index("--pull") + 1], "never")
        self.assertTrue(all("compose.yaml" not in call for call in calls))
        self.assertEqual({path.name for path in self.deployment.iterdir()}, {"deploy.sh", "compose.image.yaml"})
        self.assertEqual(list((self.root / "work").iterdir()), [])

    def test_custom_port_and_busy_upgrade(self):
        self.environment["QUIETDESK_RELAY_PORT"] = "9009"
        self.deploy("--ip", "192.0.2.10")
        self.assertEqual(Path(str(self.log)+".ports").read_text(), "9010")
        self.log.unlink()
        self.environment["FIXTURE_BUSY"] = "1"
        _, calls = self.deploy("--ip", "192.0.2.10", success=False)
        self.assertFalse(any("up" in c or "run" in c for c in calls))

    def test_source_default_remains_build_and_explicit_pull_uses_image_configuration(self):
        shutil.copy2(ROOT / "relay/compose.yaml", self.deployment / "compose.yaml")
        _, calls = self.deploy("--ip", "192.0.2.10")
        self.assertTrue(any(call[-2:] == ["build", "relay"] for call in calls))
        self.assertFalse(any(call[-2:] == ["pull", "relay"] for call in calls))
        self.log.unlink()
        _, calls = self.deploy("--pull", "--ip", "192.0.2.10")
        self.assertFalse(any("build" in call for call in calls))
        self.assertTrue(any(call[-2:] == ["pull", "relay"] for call in calls))
        self.assertTrue(all("compose.yaml" not in call for call in calls))

    def test_pull_or_provision_failure_never_starts_or_deletes_service(self):
        for stage in ["info", "pull", "run"]:
            with self.subTest(stage=stage):
                self.log.unlink(missing_ok=True)
                _, calls = self.deploy("--ip", "192.0.2.10", success=False, failure=stage)
                self.assertFalse(any("up" in call or "down" in call or "stop" in call for call in calls))
                self.assertEqual(list((self.root / "work").iterdir()), [])

    def test_manual_certificate_paths_with_spaces_are_streamed_without_host_mounts(self):
        certificate, key = self.root / "chain with spaces.pem", self.root / "private with spaces.pem"
        certificate.write_bytes(b"public fixture")
        key.write_bytes(b"private fixture")
        result, calls = self.deploy(str(certificate), str(key))
        self.assertNotIn(key.read_bytes(), result.stdout + result.stderr)
        self.assertFalse(any("--volume" in call or "-v" in call for call in calls))
        with tarfile.open(self.root / "input.tar") as archive:
            self.assertEqual(set(archive.getnames()), {"fullchain.pem", "privkey.pem"})
            self.assertEqual(archive.extractfile("privkey.pem").read(), key.read_bytes())
        self.assertEqual(list((self.root / "work").iterdir()), [])

    def test_missing_configuration_and_invalid_ip_do_not_call_docker(self):
        self.deploy("--ip", "192.0.2.1,DNS:other", success=False)
        self.assertFalse(self.log.exists())
        (self.deployment / "compose.image.yaml").unlink()
        self.deploy("--ip", "192.0.2.10", success=False)
        self.assertFalse(self.log.exists())


    def test_ticket_only_ip_provisions_public_keys_without_host_mounts(self):
        public_keys = self.root / "ticket keys.txt"
        public_keys.write_bytes(b"ticket public fixture\n")
        issuer = "a" * 32
        result, calls = self.deploy("--ticket-key-file", str(public_keys), "--ticket-issuer", issuer, "--node-id", "rfixture",
                                    "--no-access-key", "--ip", "192.0.2.10")
        provision = next(call for call in calls if "run" in call)
        self.assertEqual(provision[provision.index("provision") + 1:],
                         ["--ticket-issuer", issuer, "--node-id", "rfixture", "--no-access-key", "--ip", "192.0.2.10"])
        with tarfile.open(self.root / "input.tar") as archive:
            self.assertEqual(archive.getnames(), ["ticket.keys"])
            self.assertEqual(archive.extractfile("ticket.keys").read(), public_keys.read_bytes())
        self.assertFalse(any("--volume" in call or "-v" in call for call in calls))
        self.assertNotIn(b"cat /var/lib/quietdesk-relay/access.key", result.stdout)

    def test_partial_ticket_options_and_missing_key_file_fail_before_docker(self):
        self.deploy("--no-access-key", "--ip", "192.0.2.10", success=False)
        self.deploy("--ticket-key-file", str(self.root / "missing"), "--ticket-issuer", "a" * 32, "--node-id", "rfixture",
                    "--ip", "192.0.2.10", success=False)
        self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
