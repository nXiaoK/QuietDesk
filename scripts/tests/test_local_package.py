import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import local_package as package


class LocalPackages(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.preview = dict(version="0.8.0", build=25, revision="a"*40, mode="preview")

    def test_preview_ignores_external_identity_and_tokens(self):
        values = {name: "unused" for name in ("GH_TOKEN", "GITHUB_TOKEN", "SIGNING_IDENTITY",
                  "QUIETDESK_UPDATE_SIGNING_KEY", "QUIETDESK_ANDROID_KEYSTORE",
                  "QUIETDESK_ANDROID_KEYSTORE_PASS", "QUIETDESK_UPDATE_FEED_URL")}
        with patch.dict(os.environ, values):
            for part in package.PARTS:
                env = package.build_environment(self.preview, part)
                self.assertFalse(set(values) & set(env))
            self.assertEqual(package.build_environment(self.preview, "macos")["QUIETDESK_ADHOC_SIGNING"], "1")

    def test_release_missing_pins_and_in_tree_keystore(self):
        meta = dict(self.preview, mode="candidate")
        with patch.dict(os.environ, {}, clear=True):
            for part in ("macos", "android"):
                with self.assertRaises(ValueError):
                    package.build_environment(meta, part)
            os.environ.update(QUIETDESK_ANDROID_KEYSTORE=str(package.ROOT / "ignored"),
                              QUIETDESK_ANDROID_KEYSTORE_PASS="unused",
                              QUIETDESK_ANDROID_SIGNING_CERT_SHA256="a"*64)
            with self.assertRaises(ValueError):
                package.build_environment(meta, "android")

    def test_parts_have_disjoint_public_artifacts(self):
        inventory = package.files_for(self.preview)
        self.assertEqual(set(inventory), set(package.PARTS))
        paths = [p for checksum, files in inventory.values() for p in [checksum, *files]]
        self.assertEqual(len(paths), len(set(paths)))
        self.assertNotIn(package.RECEIPT, paths)
        self.assertTrue(all("/" not in name for name in paths))

    def test_hash_mismatch_duplicate_path_injection_and_symlink(self):
        folder = self.folder
        table, names = package.files_for(self.preview)["linux-amd64"]
        deb = folder / names[0]
        deb.write_bytes(b"fixture")
        line = package.digest(deb)[7:] + "  " + deb.name + "\n"
        for table_bytes in ("", line * 2, line.replace(deb.name, "../other"), line.replace("  ", "  /")):
            (folder / table).write_text(table_bytes)
            with self.assertRaises(ValueError):
                package.checked(self.preview, "linux-amd64", folder)
        (folder / table).write_text(line)
        self.assertEqual(package.checked(self.preview, "linux-amd64", folder)["build"], 25)
        deb.write_bytes(b"modified")
        with self.assertRaises(ValueError):
            package.checked(self.preview, "linux-amd64", folder)
        deb.rename(folder / "moved")
        deb.symlink_to("moved")
        with self.assertRaises(ValueError):
            package.checked(self.preview, "linux-amd64", folder)

    def test_preview_mac_cannot_be_relabelled(self):
        table, files = package.files_for(self.preview)["macos"]
        for name in files:
            path = self.folder / name
            if path.suffix == ".dmg":
                path.write_bytes(b"fixture")
            else:
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("QuietDesk.app/Contents/Info.plist", plistlib.dumps(dict(
                        CFBundleIdentifier="local.quietdesk.checks.package", CFBundleShortVersionString="0.8.0",
                        CFBundleVersion="25", QuietDeskBuildRevision=self.preview["revision"])))
        (self.folder / table).write_text("".join(
            package.digest(self.folder / f)[7:] + "  " + f + "\n" for f in files))
        package.checked(self.preview, "macos", self.folder)
        for change in (dict(mode="candidate"), dict(revision="c"*40)):
            with self.assertRaises(ValueError):
                package.checked({**self.preview, **change}, "macos", self.folder)

    @patch("local_package.git", return_value=" M file")
    def test_dirty_source_does_not_build(self, git):
        with self.assertRaises(ValueError):
            package.metadata(False)

    def test_existing_output_is_not_replaced(self):
        with patch.object(package, "OUTPUT", self.folder), patch("local_package.build") as build:
            (package.destination(self.preview) / "ios").mkdir(parents=True)
            with self.assertRaises(FileExistsError):
                package.package(self.preview, "ios")
            build.assert_not_called()
