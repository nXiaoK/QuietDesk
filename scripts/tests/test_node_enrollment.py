import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
ADMIN = "https://admin.example"
HEADSCALE = "https://headscale.example"
LATEST_IMAGE_ID = "sha256:" + "a" * 64


class NodeEnrollmentTests(unittest.TestCase):
    def run_installer(self, directory, statuses=(), redeem_status=204, healthy=True, reason="", *, relay=False, redeem_body="", migrate=False):
        installer = directory / "install.sh"
        source = (ROOT / "server/deploy/enroll-node.sh").read_text()
        installer.write_text(source.replace("/var/lib/quietdesk-node-enrollment/$project",
                                            str(directory / "state")))
        tools = {
            "uname": 'case "$1" in -m) echo x86_64 ;; *) echo Linux ;; esac',
            "id": "echo 0",
            "flock": "exit 0",
            "sleep": "exit 0",
            "docker": """
echo "$*" >>"$FIXTURE/docker-calls"
case "$1 $2" in
    'container inspect')
        case "$3" in *-before-update) [ -e "$FIXTURE/backup" ] ;; *) [ -e "$FIXTURE/container" ] ;; esac ;;
    'rename '*)
        case "$3" in *-before-update) mv "$FIXTURE/container" "$FIXTURE/backup" ;; *) mv "$FIXTURE/backup" "$FIXTURE/container" ;; esac ;;
    'rm '*-before-update) rm -f "$FIXTURE/backup" ;;
    'pull '*) exit 81 ;;
    'load --input')
        test -s "$3" || exit 1
        echo 'Loaded image: quietdesk-relay-bootstrap:1.2.3-amd64'
        echo "$LATEST_IMAGE_ID" >"$FIXTURE/image-id"
        ;;
    'image inspect') case "$4" in *Architecture*) echo 'linux/amd64' ;; *) cat "$FIXTURE/image-id" ;; esac ;;
    'rm -f') rm -f "$FIXTURE/container" ;;
    'run --rm')
        case "$*" in *usage.key*) [ ! -e "$FIXTURE/usage-write-fails" ] || exit 1; cat >"$FIXTURE/usage.key" ;; esac
        ;;
    'run -d')
        echo "$LATEST_IMAGE_ID" >"$FIXTURE/container"
        echo 'Status: Downloaded newer image' >&2
        ;;
    'inspect -f')
        case "$3" in
            *Config.Labels*) echo "${4%-before-update}" ;;
            *'{{.Image}}'*) cat "$FIXTURE/container" ;;
            *State.Health*) if [ -e "$FIXTURE/fail-new" ] && grep -qx "$LATEST_IMAGE_ID" "$FIXTURE/container"; then echo unhealthy; else echo healthy; fi ;;
            *) echo 'Container status: restarting (exit code 1)' ;;
        esac
        ;;
    'exec quietdesk-enrolled-relay-r1')
        if [ "$3" = wget ]; then
            echo '{"activeTunnels":0,"pendingTunnels":0,"datagramSessions":0}'
        else echo 'sha256 Fingerprint=AA:BB'; fi ;;
    'exec quietdesk-enrolled-headscale')
        case "$4" in
            health) [ "$HEALTHY" = 1 ] ;;
            apikeys) echo 'fake-management-key' ;;
        esac
        ;;
esac
""",
            "curl": """
out=''
url=''
headers=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -D) headers="$2"; shift ;;
        https://*) url="$1" ;;
    esac
    shift
done
printf '%s\n' "$url" >>"$FIXTURE/requests"
case "$url" in
    */headscale-config) echo 'fixture: true' >"$out" ;;
    */relay-image/amd64)
        [ ! -e "$FIXTURE/manager-offline" ] || exit 22
        printf 'fixture image' >"$out"
        hash="$(sha256sum "$out")"
        [ ! -e "$FIXTURE/wrong-digest" ] || hash="0000000000000000000000000000000000000000000000000000000000000000"
        printf 'HTTP/2 200\\r\\nX-QuietDesk-SHA256: %s\\r\\n' "${hash%% *}" >"$headers"
        ;;
    */relay-keys) echo 'fixture relay public keys' >"$out" ;;
    */version)
        status="$(head -n 1 "$FIXTURE/statuses")"
        if [ -n "$status" ]; then
            sed '1d' "$FIXTURE/statuses" >"$FIXTURE/remaining"
            mv "$FIXTURE/remaining" "$FIXTURE/statuses"
        fi
        printf '%s' "${status:-502}"
        ;;
    */redeem)
        printf 'HTTP/2 %s\r\nx-quietdesk-enrollment-reason: %s\r\n\r\n' \
            "$REDEEM_STATUS" "$REDEEM_REASON" >"$headers"
        [ -z "$REDEEM_BODY" ] || printf '%s\n' "$REDEEM_BODY" >"$out"
        printf '%s' "$REDEEM_STATUS"
        ;;
    *) exit 99 ;;
esac
""",
        }
        for name, body in tools.items():
            executable = directory / name
            executable.write_text("#!/bin/sh\n" + body + "\n")
            executable.chmod(0o755)
        (directory / "statuses").write_text("".join(f"{status}\n" for status in statuses))
        environment = {**os.environ, "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}",
                       "FIXTURE": str(directory), "TMPDIR": str(directory),
                       "REDEEM_STATUS": str(redeem_status), "HEALTHY": str(int(healthy)),
                       "REDEEM_REASON": reason, "REDEEM_BODY": redeem_body, "LATEST_IMAGE_ID": LATEST_IMAGE_ID}
        args = ["headscale", ADMIN, HEADSCALE]
        if relay:
            args = ["relay", ADMIN, "tls://192.0.2.1:7443", "r1", "fixture-issuer", "192.0.2.1", "7443"]
        if migrate:
            args.append("--migrate")
        result = subprocess.run(["sh", str(installer), *args],
                                input="fake-ticket\n", env=environment, capture_output=True,
                                text=True, timeout=10)
        self.assertNotIn("fake-ticket", result.stderr + result.stdout)
        self.assertNotIn("fake-management-key", result.stderr + result.stdout)
        if redeem_body:
            self.assertNotIn(redeem_body, result.stderr + result.stdout)
        return result

    def test_relay_installs_from_management_and_restarts_without_registry(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            (directory / "image-id").write_text("old-cached-image")
            docker_log = directory / "docker-calls"
            result = self.run_installer(directory, relay=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = docker_log.read_text().splitlines()
            self.assertFalse(any(call.startswith("pull ") for call in calls))
            self.assertEqual(len([c for c in calls if c.startswith("load --input ")]), 1)
            self.assertIn(f"{ADMIN}/node-enrollment/relay-image/amd64", (directory / "requests").read_text().splitlines())
            provision, start = [call for call in calls if call.startswith("run ")]
            self.assertIn(f"--entrypoint /usr/local/bin/provision-relay {LATEST_IMAGE_ID} ", provision)
            self.assertEqual(start.split()[-1], LATEST_IMAGE_ID)

            (directory / "registry-offline").touch()
            docker_log.write_text("")
            result = self.run_installer(directory, relay=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("already enrolled and healthy", result.stdout)
            calls = docker_log.read_text().splitlines()
            self.assertIn("start quietdesk-enrolled-relay-r1", calls)
            self.assertFalse(any(call.startswith(("pull ", "run ")) for call in calls))

    def test_relay_installs_issued_usage_key_and_restarts_with_usage_reporting(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            usage_key = "5a" * 32
            result = self.run_installer(directory, redeem_status=200, relay=True, redeem_body=usage_key)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((directory / "usage.key").read_text().strip(), usage_key)
            calls = (directory / "docker-calls").read_text()
            self.assertNotIn(usage_key, calls)
            started = [call for call in calls.splitlines() if call.startswith("run -d ")]
            self.assertEqual(len(started), 2)
            self.assertNotIn("--usage-url", started[0])
            self.assertIn(f" {LATEST_IMAGE_ID} --listen :7443 ", started[1])
            self.assertIn(f"--usage-url {ADMIN}/api/v1/relay/usage "
                          "--usage-key-file /var/lib/quietdesk-relay/usage.key", started[1])
            self.assertIn("--ticket-issuer fixture-issuer --node-id r1 ", started[1])

            # A run interrupted between removing and recreating the container resumes with the same image.
            (directory / "container").unlink()
            (directory / "registry-offline").touch()
            (directory / "docker-calls").write_text("")
            result = self.run_installer(directory, relay=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            resumed = [call for call in (directory / "docker-calls").read_text().splitlines() if call.startswith("run ")]
            self.assertEqual(len(resumed), 1)
            self.assertIn(f" {LATEST_IMAGE_ID} --listen :7443 ", resumed[0])

    def test_missing_management_image_stops_before_provisioning_or_redeeming(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            (directory / "image-id").write_text("old-cached-image")
            (directory / "manager-offline").touch()
            (directory / "requests").touch()
            result = self.run_installer(directory, relay=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Cannot download the relay image from the management server", result.stderr)
            calls = (directory / "docker-calls").read_text().splitlines()
            self.assertFalse(any(call.startswith("run ") for call in calls))
            self.assertNotIn(f"{ADMIN}/node-enrollment/redeem", (directory / "requests").read_text().splitlines())

    def test_corrupt_manager_image_never_reaches_docker_or_redeems(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            (directory / "wrong-digest").touch()
            result = self.run_installer(directory, relay=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("load --input", (directory / "docker-calls").read_text())
            self.assertNotIn(f"{ADMIN}/node-enrollment/redeem", (directory / "requests").read_text().splitlines())

    def test_interrupted_credential_install_resumes_without_a_second_redemption(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            failure = directory / "usage-write-fails"
            failure.touch()
            key = "3b" * 32
            result = self.run_installer(directory, relay=True, redeem_status=200, redeem_body=key)
            self.assertNotEqual(result.returncode, 0)
            pending = directory / "state/usage.pending"
            self.assertEqual(pending.read_text().strip(), key)
            self.assertEqual(pending.stat().st_mode & 0o777, 0o600)
            failure.unlink()
            result = self.run_installer(directory, relay=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(pending.exists())
            self.assertEqual((directory / "usage.key").read_text().strip(), key)
            self.assertEqual((directory / "requests").read_text().splitlines().count(f"{ADMIN}/node-enrollment/redeem"), 1)

    def test_existing_enrolled_relay_migration_preserves_registration_and_rolls_back(self):
        old = "sha256:" + "b" * 64
        for broken in [False, True]:
            with self.subTest(broken=broken), tempfile.TemporaryDirectory() as fixture:
                directory = Path(fixture)
                root = directory / "state"
                root.mkdir()
                (root / "usage").touch()
                (root / "enrolled").touch()
                (root / "image").write_text(old + "\n")
                (directory / "container").write_text(old + "\n")
                if broken:
                    (directory / "fail-new").touch()
                result = self.run_installer(directory, relay=True, migrate=True)
                self.assertEqual(result.returncode, 1 if broken else 0, result.stderr)
                expected = old if broken else LATEST_IMAGE_ID
                self.assertEqual((directory / "container").read_text().strip(), expected)
                self.assertEqual((root / "image").read_text().strip(), expected)
                self.assertFalse((directory / "backup").exists())
                self.assertFalse((root / "migrating").exists())
                self.assertEqual((directory / "requests").read_text().splitlines(),
                                 [f"{ADMIN}/node-enrollment/relay-image/amd64"])

    def test_public_proxy_unready_does_not_submit_ticket_and_can_resume(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            result = self.run_installer(directory, [502] * 6)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(f"GET {HEADSCALE}/version (HTTP 502)", result.stderr)
            self.assertIn("did not redeem the ticket", result.stderr)
            self.assertFalse((directory / "state/enrolled").exists())
            self.assertEqual((directory / "requests").read_text().splitlines(),
                             [f"{ADMIN}/node-enrollment/headscale-config"] + [f"{HEADSCALE}/version"] * 6)

            result = self.run_installer(directory, [503, 200])
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((directory / "requests").read_text().splitlines()[-3:],
                             [f"{HEADSCALE}/version"] * 2 + [f"{ADMIN}/node-enrollment/redeem"])
            self.assertTrue((directory / "state/enrolled").exists())
            self.assertFalse((directory / "state/headscale.key").exists())

    def test_admin_502_after_healthy_proxy_does_not_repeat_post(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            result = self.run_installer(directory, [200], redeem_status=502,
                                        reason="headscale_node_api_http_401")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(f"POST {ADMIN}/node-enrollment/redeem (HTTP 502)", result.stderr)
            self.assertIn("QuietDesk enrollment reason: headscale_node_api_http_401", result.stderr)
            self.assertIn("ticket may already have been consumed", result.stderr)
            self.assertIn("Downloaded newer image", result.stderr)
            self.assertEqual((directory / "requests").read_text().splitlines().count(
                f"{ADMIN}/node-enrollment/redeem"), 1)
            self.assertFalse((directory / "state/enrolled").exists())

    def test_proxy_error_does_not_print_unstructured_reason(self):
        with tempfile.TemporaryDirectory() as fixture:
            result = self.run_installer(Path(fixture), [200], redeem_status=502,
                                        reason="<html>untrusted-content</html>")
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("untrusted-content", result.stderr)
            self.assertNotIn("QuietDesk enrollment reason:", result.stderr)

    def test_local_health_failure_reports_container_status(self):
        with tempfile.TemporaryDirectory() as fixture:
            directory = Path(fixture)
            result = self.run_installer(directory, [], healthy=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Container status: restarting (exit code 1)", result.stderr)
            self.assertIn("docker logs --tail 50 quietdesk-enrolled-headscale", result.stderr)
            self.assertEqual((directory / "requests").read_text().splitlines(),
                             [f"{ADMIN}/node-enrollment/headscale-config"])
