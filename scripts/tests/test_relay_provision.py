import base64
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class RelayProvisionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The relay image runs Alpine's OpenSSL 3. OpenSSL 1.1 (the macOS runner default) also has
        # -checkip but refuses the provisioned leaf as its own trusted anchor during verify.
        candidates = []
        if shutil.which("brew"):
            prefix = subprocess.run(["brew", "--prefix", "openssl@3"], capture_output=True, text=True)
            if prefix.returncode == 0:
                candidates.append(str(Path(prefix.stdout.strip()) / "bin/openssl"))
        candidates.append(shutil.which("openssl"))
        for candidate in filter(None, candidates):
            if not Path(candidate).is_file():
                continue
            version = re.match(r"OpenSSL (\d+)\.", subprocess.run([candidate, "version"], capture_output=True, text=True).stdout)
            help_text = subprocess.run([candidate, "x509", "-help"], capture_output=True, text=True)
            if version and int(version[1]) >= 3 and "-checkip" in help_text.stdout + help_text.stderr:
                cls.openssl_binary = candidate
                cls.openssl_environment = {**os.environ, "PATH": str(Path(candidate).parent) + os.pathsep + os.environ.get("PATH", "")}
                return
        raise unittest.SkipTest("Relay provisioner checks require OpenSSL 3, matching the relay image")

    def setUp(self):
        (ROOT / "work").mkdir(exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(prefix="relay-provision-check-", dir=ROOT / "work")
        self.root = Path(self.temporary.name)
        self.tls, self.state = self.root / "tls", self.root / "state"
        self.tls.mkdir(mode=0o700)
        self.state.mkdir(mode=0o700)
        # Run the actual provisioner with only its two volume paths isolated.
        source = (ROOT / "relay/docker/provision.sh").read_text()
        self.script = self.root / "provision.sh"
        self.relay = self.root / "quietdesk-relay"
        self.entrypoint = self.root / "entrypoint.sh"

        def isolated(text):
            return (text.replace("/etc/quietdesk-relay", str(self.tls)).replace("/var/lib/quietdesk-relay", str(self.state))
                    .replace("/usr/local/bin/quietdesk-relay", str(self.relay)))

        self.script.write_text(isolated(source).replace("/usr/local/bin/relay-entrypoint", str(self.entrypoint)))
        self.entrypoint.write_text(isolated((ROOT / "relay/docker/entrypoint.sh").read_text()))
        self.entrypoint.chmod(0o755)

    def tearDown(self):
        self.temporary.cleanup()

    def provision(self, *arguments, success=True, archive=None):
        result = subprocess.run(["sh", str(self.script), *arguments], input=archive, capture_output=True, env=self.openssl_environment)
        self.assertEqual(result.returncode == 0, success, result.stderr.decode())
        return result

    def openssl(self, *arguments):
        return subprocess.check_output([self.openssl_binary, *arguments], stderr=subprocess.DEVNULL)

    def provision_tickets(self, *options, keys=None, issuer="a" * 32, success=True):
        if not self.relay.exists():
            subprocess.run(["go", "-C", str(ROOT / "relay"), "build", "-mod=readonly", "-o", str(self.relay),
                            "./cmd/quietdesk-relay"], check=True)
        if keys is None:
            keys = b"key1 " + base64.urlsafe_b64encode(bytes(32)).rstrip(b"=") + b"\n"
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w") as bundle:
            entry = tarfile.TarInfo("ticket.keys")
            entry.mode, entry.size = 0o600, len(keys)
            bundle.addfile(entry, io.BytesIO(keys))
        return self.provision("--ticket-issuer", issuer, "--node-id", "rfixture", *options, "--ip", "192.0.2.10",
                              archive=archive.getvalue(), success=success)

    def auth_metadata(self):
        return subprocess.check_output([str(self.entrypoint), "--auth-metadata"], text=True).split()

    def test_fresh_ticket_only_creates_no_access_key_and_retains_mode_on_renewal(self):
        self.provision_tickets("--no-access-key")
        self.assertEqual(self.auth_metadata(), ["ticket-only", "a" * 32, "rfixture"])
        self.assertEqual(list(self.state.iterdir()), [])
        certificate = (self.tls / "fullchain.pem").read_bytes()
        authority = (self.tls / "tickets.conf").read_bytes()
        self.provision("--ip", "192.0.2.10")
        self.assertEqual(list(self.state.iterdir()), [])
        self.assertEqual((self.tls / "fullchain.pem").read_bytes(), certificate)
        self.assertEqual((self.tls / "tickets.conf").read_bytes(), authority)
        self.provision_tickets(keys=b"key2 " + base64.urlsafe_b64encode(bytes([1]) * 32).rstrip(b"=") + b"\n")
        self.assertEqual(self.auth_metadata()[0], "ticket-only")
        self.assertEqual(list(self.state.iterdir()), [])

    def test_dual_ticket_only_and_explicit_access_restore_preserve_the_original_key_and_registry(self):
        self.provision("--ip", "192.0.2.10")
        active = self.state / "access.key"
        inactive = self.state / "access.key.disabled"
        registry = self.state / "devices.json"
        registry.write_bytes(b'{"version":1,"owners":{}}')
        registry.chmod(0o600)
        original_key, original_registry = active.read_bytes(), registry.read_bytes()
        self.provision_tickets()
        self.assertEqual(self.auth_metadata()[0], "dual")
        self.assertEqual(active.read_bytes(), original_key)
        self.provision_tickets("--no-access-key")
        self.assertFalse(active.exists())
        self.assertEqual(inactive.read_bytes(), original_key)
        self.assertEqual(inactive.stat().st_mode & 0o777, 0o600)
        self.assertEqual(registry.read_bytes(), original_registry)
        self.provision_tickets("--with-access-key")
        self.assertEqual(self.auth_metadata()[0], "dual")
        self.assertEqual(active.read_bytes(), original_key)
        self.assertFalse(inactive.exists())
        self.assertEqual(registry.read_bytes(), original_registry)

    def test_invalid_ticket_material_leaves_the_previous_files_untouched(self):
        self.provision_tickets()
        paths = list(self.tls.iterdir()) + list(self.state.iterdir())
        before = {path: path.read_bytes() for path in paths}
        self.provision_tickets("--no-access-key", keys=b"not a public key\n", success=False)
        self.provision_tickets("--no-access-key", issuer="bad-issuer", success=False)
        self.assertEqual({path: path.read_bytes() for path in paths}, before)
        self.assertEqual(set(paths), {*self.tls.iterdir(), *self.state.iterdir()})

    def test_interrupted_access_restore_keeps_the_key_disabled(self):
        self.provision("--ip", "192.0.2.10")
        self.provision_tickets("--no-access-key")
        inactive = self.state / "access.key.disabled"
        original = inactive.read_bytes()
        tools = self.root / "bin"
        tools.mkdir()
        replace = tools / "mv"
        replace.write_text('#!/bin/sh\ncase "$2" in */tickets.conf) exit 1 ;; esac\nexec /bin/mv "$@"\n')
        replace.chmod(0o755)
        self.openssl_environment = {**self.openssl_environment, "PATH": str(tools) + os.pathsep + self.openssl_environment["PATH"]}
        self.provision_tickets("--with-access-key", success=False)
        self.assertEqual(self.auth_metadata()[0], "ticket-only")
        self.assertEqual(inactive.read_bytes(), original)
        self.assertFalse((self.state / "access.key").exists())

    def test_first_ip_deployment_generates_valid_identity_and_reuses_it(self):
        result = self.provision("--ip", "192.0.2.10")
        certificate = self.tls / "fullchain.pem"
        der = self.openssl("x509", "-in", str(certificate), "-outform", "DER")
        fingerprint = ":".join(re.findall("..", hashlib.sha256(der).hexdigest().upper()))
        self.assertIn(fingerprint.encode(), result.stdout)
        self.openssl("x509", "-in", str(certificate), "-noout", "-checkip", "192.0.2.10")
        self.openssl("verify", "-trusted", str(certificate), "-verify_ip", "192.0.2.10", "-purpose", "sslserver", str(certificate))
        code = (self.state / "access.key").read_bytes()
        self.assertRegex(code.decode(), r"^[0-9a-f]{64}\n$")
        self.assertNotIn(code.strip(), result.stdout + result.stderr)
        for path in [certificate, self.tls / "privkey.pem", self.state / "access.key"]:
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.stat().st_nlink, 1)
        (self.state / "devices.json").write_text('{"version":1,"owners":{}}')
        before = {path: path.read_bytes() for path in [certificate, self.tls / "privkey.pem", self.state / "access.key", self.state / "devices.json"]}
        self.provision("--ip", "192.0.2.10")
        for path, data in before.items():
            self.assertEqual(path.read_bytes(), data)
        self.provision("--ip", "192.0.2.11", success=False)
        for path, data in before.items():
            self.assertEqual(path.read_bytes(), data)

    def test_ipv6_and_invalid_addresses(self):
        for address in ["", "example.com", "1.2.3.4,DNS:other", "999.1.1.1", "::::"]:
            with self.subTest(address=address):
                self.provision("--ip", address, success=False)
                self.assertFalse((self.tls / "fullchain.pem").exists())
                self.assertFalse((self.state / "access.key").exists())
        self.provision("--ip", "2001:db8::10")
        self.openssl("x509", "-in", str(self.tls / "fullchain.pem"), "-noout", "-checkip", "2001:db8::10")

    def test_partial_identity_and_lost_access_key_are_not_reset(self):
        (self.tls / "privkey.pem").write_text("incomplete fixture")
        self.provision("--ip", "192.0.2.10", success=False)
        self.assertEqual((self.tls / "privkey.pem").read_text(), "incomplete fixture")
        (self.tls / "privkey.pem").unlink()
        (self.state / "devices.json").write_text('{"version":1,"owners":{}}')
        self.provision("--ip", "192.0.2.10", success=False)
        self.assertFalse((self.state / "access.key").exists())
        self.assertFalse((self.tls / "fullchain.pem").exists())
        (self.state / "devices.json").unlink()
        (self.state / "access.key").write_text("existing access fixture")
        self.provision("--ip", "192.0.2.10", success=False)
        self.assertFalse((self.tls / "fullchain.pem").exists())
        self.assertEqual((self.state / "access.key").read_text(), "existing access fixture")

    def test_expired_identity_and_manual_mismatch_preserve_installed_files(self):
        self.provision("--ip", "192.0.2.10")
        certificate, key = self.tls / "fullchain.pem", self.tls / "privkey.pem"
        expired = self.root / "expired.pem"
        csr = self.root / "expired.csr"
        self.openssl("req", "-new", "-key", str(key), "-subj", "/CN=fixture", "-addext", "subjectAltName=IP:192.0.2.10", "-out", str(csr))
        (self.root / "index").write_text("")
        (self.root / "serial").write_text("01\n")
        configuration = self.root / "ca.cnf"
        configuration.write_text(f"[ca]\ndefault_ca=node\n[node]\ndatabase={self.root}/index\nserial={self.root}/serial\n"
                                 f"new_certs_dir={self.root}\ndefault_md=sha256\npolicy=policy\ncopy_extensions=copy\n"
                                 "[policy]\ncommonName=supplied\n")
        self.openssl("ca", "-batch", "-selfsign", "-notext", "-config", str(configuration), "-keyfile", str(key),
                     "-cert", str(certificate), "-in", str(csr), "-out", str(expired),
                     "-startdate", "200101000000Z", "-enddate", "210101000000Z")
        certificate.write_bytes(expired.read_bytes())
        self.provision("--ip", "192.0.2.10", success=False)
        self.assertEqual(certificate.read_bytes(), expired.read_bytes())
        # A valid but unrelated private key must not replace the existing pair.
        candidate = self.root / "candidate"
        candidate.mkdir()
        self.openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=fixture",
                     "-addext", "subjectAltName=IP:192.0.2.10", "-keyout", str(candidate / "privkey.pem"),
                     "-out", str(candidate / "fullchain.pem"))
        (candidate / "privkey.pem").write_bytes(key.read_bytes())
        archive = self.root / "tls.tar"
        with tarfile.open(archive, "w") as bundle:
            for name in ["fullchain.pem", "privkey.pem"]:
                bundle.add(candidate / name, arcname=name)
        before = certificate.read_bytes(), key.read_bytes()
        self.provision(success=False, archive=archive.read_bytes())
        self.assertEqual((certificate.read_bytes(), key.read_bytes()), before)


if __name__ == "__main__":
    unittest.main()
