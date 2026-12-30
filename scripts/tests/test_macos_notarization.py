import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("notarized", ROOT / "scripts/package-notarized-macos.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class NotarizedPackagingTests(unittest.TestCase):
    def test_rejection_and_stapling_failure_leave_no_download_then_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "QuietDeskAssist.app"
            contents = app / "Contents"
            contents.mkdir(parents=True)
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "local.quietdesk.assist", "CFBundleExecutable": "QuietDeskAssist",
                "CFBundleShortVersionString": "0.8.0", "CFBundleVersion": "31",
            }))
            output = root / "output"
            accepted = False
            staple_available = False
            stapled = False

            def fake_run(*command, capture=False):
                nonlocal stapled
                if command[0] == "ditto":
                    source, target = command[-2:]
                    if source.is_dir() and target.suffix == ".zip":
                        with zipfile.ZipFile(target, "w") as archive:
                            archive.writestr("fixture-ticket", str(stapled))
                    else:
                        shutil.copytree(source, target)
                elif command[:3] == ("xcrun", "lipo", "-archs"):
                    return "arm64 x86_64"
                elif command[:3] == ("xcrun", "notarytool", "submit"):
                    return json.dumps({"id": "fixture-job"})
                elif command[:3] == ("xcrun", "notarytool", "wait"):
                    return json.dumps({"status": "Accepted" if accepted else "Invalid"})
                elif command[:3] == ("xcrun", "stapler", "staple"):
                    if not staple_available:
                        raise subprocess.CalledProcessError(1, command)
                    stapled = True
                elif command[:3] == ("xcrun", "stapler", "validate"):
                    self.assertTrue(stapled)
                elif command[:2] == ("codesign", "--display"):
                    return "CodeDirectory flags=0x10000(runtime)\nTimestamp=fixture time"
                elif command[0] not in ("codesign", "syspolicy_check", "unzip"):
                    self.fail(command)

            with patch.object(module, "run", side_effect=fake_run):
                def package():
                    module.package(app, output, "0.8.0", 31, "", "A" * 40, ())

                with self.assertRaisesRegex(ValueError, "did not accept"):
                    package()
                self.assertEqual(list(output.iterdir()), [])
                accepted = True
                with self.assertRaises(subprocess.CalledProcessError):
                    package()
                self.assertEqual(list(output.iterdir()), [])
                staple_available = True
                package()
            archive_path = output / "QuietDeskAssist-0.8.0-macOS-universal-notarized.zip"
            with zipfile.ZipFile(archive_path) as archive:
                self.assertEqual(archive.read("fixture-ticket"), b"True")

    def test_main_app_signs_and_verifies_all_nested_helpers_before_submission(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "QuietDesk.app"
            contents = app / "Contents"
            contents.mkdir(parents=True)
            rev = "a" * 40
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "local.quietdesk.app", "CFBundleExecutable": "QuietDesk",
                "CFBundleShortVersionString": "0.8.0", "CFBundleVersion": "31", "QuietDeskBuildRevision": rev,
            }))
            signed = []
            def fake_run(*command, capture=False):
                if command[:2] == ("ditto", "-c"):
                    raise StopIteration
                if command[0] == "ditto":
                    shutil.copytree(command[-2], command[-1])
                elif command[:3] == ("xcrun", "lipo", "-archs"):
                    return "arm64 x86_64"
                elif command[0] == "codesign":
                    signed.append(command[-1].name)
                return ""
            with patch.object(module, "run", side_effect=fake_run), patch.object(module, "verify_signature") as verified:
                with self.assertRaises(StopIteration):
                    module.package(app, root / "out", "0.8.0", 31, rev, "B" * 40, ())
            self.assertEqual(signed, ["QuietDeskAccountHelper", "QuietDeskWorkspace", "QuietDesk.app"])
            self.assertEqual([call.args[0].name for call in verified.call_args_list], signed)

    def test_timestamp_is_required_on_each_slice(self):
        def fake_run(*command, capture=False):
            if command[:2] == ("codesign", "--display"):
                return "CodeDirectory flags=0x10000(runtime)\n" + (
                    "Timestamp=fixture time" if "arm64" in command else ""
                )

        with patch.object(module, "run", side_effect=fake_run):
            with self.assertRaisesRegex(ValueError, "x86_64"):
                module.verify_signature(Path("fixture"), "example.fixture", "A" * 40, ("arm64", "x86_64"))

    @unittest.skipUnless(sys.platform == "darwin", "requires the native macOS verifier")
    def test_native_verifier_rejects_ad_hoc_identity_and_modified_code(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "fixture.c"
            binary = source.with_suffix("")
            source.write_text('int main(void) { return 42; }\n')
            module.run("xcrun", "clang", "-arch", "arm64", "-arch", "x86_64", source, "-o", binary)
            module.run("codesign", "--force", "--sign", "-", "--identifier", "example.fixture", binary)
            module.run("codesign", "--verify", "--strict", binary)
            with self.assertRaises(subprocess.CalledProcessError):
                module.verify_signature(binary, "example.fixture", "A" * 40, ("arm64", "x86_64"))
            # Flip a native slice's signed header byte without mutating the signature itself.
            data = bytearray(binary.read_bytes())
            first_offset = int.from_bytes(data[16:20], "big")
            data[first_offset + 24] ^= 0x80
            binary.write_bytes(data)
            with self.assertRaises(subprocess.CalledProcessError):
                module.run("codesign", "--verify", "--strict", binary, capture=True)
