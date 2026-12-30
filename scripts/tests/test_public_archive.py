import io
from pathlib import Path
import runpy
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile


SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
audit = runpy.run_path(str(SCRIPTS / "check-public-archive.py"))


class PublicArchiveTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_no_private_or_cached_paths(self):
        for name in ("server/config.go", "scripts/tests/server/main.go", "relay/node_modules/test.js",
                     "account/.env.local", "work/config", "docs/signing.p12", "scripts/fixtures/cache.tar.gz",
                     "relay/.cache/blob", "desktop/dist/app.js", "account/fixture/target/data"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                audit["check_path"](name)
        for name in ("relay/server.go", "docs/account/04-server-api.md", "scripts/tests/test_version.py"):
            audit["check_path"](name)

    def test_detect_private_code_in_fixture_and_workflow_cache(self):
        for name, content in (("account/fixture.go", b'import "quietdesk/' + b'server/private"'),
                              ("scripts/tests/mock.py", b"-----BEGIN PRIVATE KEY-----\n" + b"X"*50),
                              (".github/workflows/ci.yml", b"uses: actions/cache@sha\n  path: |\n    work/**\n"),
                              (".github/workflows/ci.yml", b"    cache-dependency-path: server/" + b"go.sum")):
            with self.subTest(name=name), self.assertRaises(ValueError):
                audit["check_content"](name, content)

    def test_removed_private_file_still_blocks_public_history(self):
        def git(*args):
            return subprocess.check_output(["git", "-C", self.root, "-c", "user.name=Fixture",
                                            "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", *args])
        git("init", "-q")
        (self.root / "LICENSE").write_text("test\n")
        git("add", "LICENSE")
        git("commit", "-qm", "root")
        scan = audit["check_history"]
        with self.assertRaisesRegex(ValueError, "history root"):
            scan(self.root)
        original = scan.__globals__["PUBLIC_ROOT"]
        self.addCleanup(scan.__globals__.__setitem__, "PUBLIC_ROOT", original)
        scan.__globals__["PUBLIC_ROOT"] = git("rev-parse", "HEAD").decode().strip()
        scan(self.root)
        (self.root / "server").mkdir()
        (self.root / "server/file").write_text("private\n")
        git("add", "server/file")
        git("commit", "-qm", "wrong")
        (self.root / "server/file").unlink()
        git("commit", "-qam", "remove")
        with self.assertRaisesRegex(ValueError, "Unexpected public path"):
            scan(self.root)

    def test_source_must_match_exact_git_file_set_and_contents(self):
        source = self.root / "Source.zip"
        expected = {"file": audit["digest"](b"v1")}
        for name, value in (("file", b"v2"), ("other", b"v1"), ("../file", b"v1")):
            with zipfile.ZipFile(source, "w") as bundle:
                bundle.writestr(f"QuietDesk/{name}", value)
            with self.assertRaises(ValueError):
                audit["verify_archive"](source, "QuietDesk", expected)
        with zipfile.ZipFile(source, "w") as bundle:
            bundle.writestr("QuietDesk/file", b"v1")
        audit["verify_archive"](source, "QuietDesk", expected)

    def test_no_links_duplicates_or_untracked_entries_in_docker_archive(self):
        path = self.root / "Docker.tar.gz"
        for name, link in (("file", True), ("file", False), ("secret", False)):
            with tarfile.open(path, "w:gz") as bundle:
                for index, entry in enumerate(("file", name)):
                    item = tarfile.TarInfo("Docker/" + entry)
                    if link and index == 0:
                        item.type = tarfile.SYMTYPE
                        item.linkname = "other"
                    bundle.addfile(item, io.BytesIO())
            with self.assertRaises(ValueError):
                audit["verify_archive"](path, "Docker", {"file": audit["digest"](b"")})

    def test_allow_only_public_candidate_names_at_current_version(self):
        for name in ("QuietDesk-0.8.5-Source.zip", "QuietDesk-0.8.5-macOS-universal-from-0.8.2-269.qdelta",
                     "QuietDesk-0.8.5-Windows-arm64-Setup.exe", "QuietDesk-Assist-0.8.5-Windows-x64.zip",
                     "QuietDesk-0.8.5-Android-arm64-v8a.apk", "QuietDesk-0.8.5-iOS-unsigned.ipa",
                     "quietdesk-client_0.8.5-273_arm64.deb.sha256", "QuietDesk-linux-update.json",
                     "QuietDesk-Relay-0.8.5-Docker.tar.gz", "QuietDesk-candidate.json", "QuietDesk-update.json",
                     "quietdesk-relay-image-linux-amd64.tar.gz", "SHA256SUMS-0.8.5-iOS.txt"):
            with self.subTest(name=name):
                self.assertTrue(audit["allowed_asset"](name, "0.8.5", 273))
        for name in ("QuietDesk-Server-0.8.5-linux-arm64.tar.gz", "quietdesk-client_0.8.5-272_arm64.deb",
                     "QuietDesk-0.8.4-Source.zip", "SHA256SUMS-0.8.5-Server.txt", "anything.zip",
                     "QuietDesk-Relay-0.8.5-Docker-source.tar.gz"):
            with self.subTest(name=name):
                self.assertFalse(audit["allowed_asset"](name, "0.8.5", 273))

    def test_reject_bad_zip_contents_and_duplicate_or_linked_assets(self):
        package = self.root / "QuietDesk-0.8.5-Windows-x64.zip"
        with zipfile.ZipFile(package, "w") as bundle:
            bundle.writestr("bin/server/code.go", b"secret")
        with self.assertRaisesRegex(ValueError, "package member"):
            audit["check_assets"]([package], self.root, "0.8.5", 273)
        with zipfile.ZipFile(package, "w") as bundle:
            bundle.writestr("bin/QuietDesk.exe", b"dummy")
        link = self.root / "QuietDesk-0.8.5-Windows-arm64.zip"
        link.symlink_to(package)
        for paths in ([package, package], [link]):
            with self.assertRaises(ValueError):
                audit["check_assets"](paths, self.root, "0.8.5", 273)
