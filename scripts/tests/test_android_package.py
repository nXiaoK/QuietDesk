import subprocess
import tempfile
import unittest
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile


BUILD_SCRIPT = Path(__file__).resolve().parents[1] / "build-android.sh"


class AndroidPackageTests(unittest.TestCase):
    def test_unsigned_apks_include_only_the_selected_compressed_native_libraries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / "base.apk"
            with ZipFile(base, "w") as apk:
                apk.writestr("resources.arsc", b"compiled resources", compress_type=ZIP_STORED)
            dex = root / "classes.dex"
            dex.write_bytes(b"compiled classes")
            account_lib = root / "account-helper"
            native_inputs = []
            abis = ("arm64-v8a", "x86_64")
            expected = {}
            for abi in abis:
                jni = root / "cargo" / abi / "libquietdesk_mobile_jni.so"
                native_inputs.extend((abi, str(jni)))
                for lib in (jni, account_lib / abi / "libquietdesk_account_helper.so"):
                    lib.parent.mkdir(parents=True)
                    contents = f"{abi}/{lib.name}".encode() * 1024
                    lib.write_bytes(contents)
                    expected[f"lib/{abi}/{lib.name}"] = contents

            for variant, selected in (("arm64-v8a", abis[:1]), ("x86_64", abis[1:]), ("universal", abis)):
                with self.subTest(variant=variant):
                    raw = root / f"{variant}.apk"
                    subprocess.run(
                        ["bash", "-c", 'source "$1"; shift; write_unsigned_apk "$@"',
                         "package", str(BUILD_SCRIPT), base, raw, dex, account_lib, variant, *native_inputs],
                        cwd=BUILD_SCRIPT.parents[1], check=True,
                    )
                    with ZipFile(raw) as apk:
                        libs = {name: data for name, data in expected.items() if name.split("/")[1] in selected}
                        self.assertCountEqual(apk.namelist(), ["resources.arsc", "classes.dex", "META-INF/LICENSE.txt", *libs])
                        self.assertEqual(apk.read("classes.dex"), dex.read_bytes())
                        self.assertEqual(apk.getinfo("resources.arsc").compress_type, ZIP_STORED)
                        for name, data in libs.items():
                            self.assertEqual(apk.getinfo(name).compress_type, ZIP_DEFLATED)
                            self.assertEqual(apk.read(name), data)

    def test_verified_apk_signer_is_pinned_across_build_tools_versions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            verifier = root / "apksigner"
            verifier.write_text('#!/bin/sh\ncat "$3"\n')
            verifier.chmod(0o755)
            transcript = root / "signatures"
            signer = "ab" * 32
            stamp = "cd" * 32

            def verify(output, expected):
                transcript.write_text(output)
                return subprocess.run(
                    ["bash", "-c", 'source "$1"; verify_apk_signature "$2" "$3" "$4"',
                     "check", str(BUILD_SCRIPT), str(verifier), str(transcript), expected],
                    capture_output=True,
                ).returncode

            for label in ("Signer #1", "V3.0 Signer:"):
                with self.subTest(label=label):
                    output = (f"{label} certificate SHA-256 digest: {signer}\n"
                              f"{label} public key SHA-256 digest: {stamp}\n"
                              f"Source Stamp Signer certificate SHA-256 digest: {stamp}\n")
                    self.assertEqual(verify(output, signer), 0)
                    self.assertNotEqual(verify(output, stamp), 0)
                    self.assertNotEqual(verify(output + f"Signer #2 certificate SHA-256 digest: {stamp}\n", signer), 0)

            verifier.write_text('#!/bin/sh\ncat "$3"\nexit 1\n')
            self.assertNotEqual(verify(output, signer), 0)
