import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
NDK_VERSION = "27.2.12479018"


def executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
    path.chmod(0o755)


class AndroidToolchainTests(unittest.TestCase):
    def test_native_builds_use_the_host_ndk_for_both_abis(self):
        for system, machine, host_tag in (("Linux", "x86_64", "linux-x86_64"),
                                          ("Darwin", "arm64", "darwin-x86_64")):
            with self.subTest(host=system), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                sdk = root / "sdk"
                ndk = sdk / "ndk" / NDK_VERSION if system == "Linux" else root / "custom ndk"
                tools = ndk / "toolchains" / "llvm" / "prebuilt" / host_tag / "bin"
                shims = root / "bin"
                executable(shims / "uname", f'case "$1" in -s) echo {system} ;; -m) echo {machine} ;; *) exit 2 ;; esac')
                executable(shims / "cmake", "echo 'cmake version 3.31.10'")
                executable(shims / "rustup", "printf '%s\\n' aarch64-linux-android x86_64-linux-android")
                executable(shims / "go", '''
while [ "$1" != -o ]; do shift; done
"$CC"
touch "$2"''')
                executable(shims / "cargo", '''
while [ "$1" != --target ]; do shift; done
case "$2" in
    aarch64-linux-android) "$CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER" ;;
    x86_64-linux-android) "$CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER" ;;
    *) exit 2 ;;
esac
mkdir -p "$CARGO_TARGET_DIR/$2/release"
touch "$CARGO_TARGET_DIR/$2/release/libquietdesk_mobile_jni.so"''')
                for compiler in ("aarch64-linux-android29-clang", "x86_64-linux-android29-clang"):
                    executable(tools / compiler, 'basename "$0" >> "$CALLS"')
                executable(tools / "llvm-strip", 'test -f "$2"; basename "$2" >> "$CALLS"')
                (ndk / "source.properties").write_text(f"Pkg.Revision = {NDK_VERSION}\n")
                platform = sdk / "platforms" / "android-37"
                platform.mkdir(parents=True)
                (platform / "android.jar").touch()
                # The native phase is complete when packaging requests its first resource compilation.
                executable(sdk / "build-tools" / "36.0.0" / "aapt2", 'test "$1" = compile; exit 73')
                env = {
                    "PATH": os.pathsep.join((str(shims), "/usr/bin", "/bin")),
                    "ANDROID_HOME": str(sdk),
                    "CALLS": str(root / "calls"),
                    "QUIETDESK_ANDROID_PLATFORM": "android-37",
                    "QUIETDESK_ANDROID_BUILD_TOOLS": "36.0.0",
                    "QUIETDESK_ANDROID_TOOLCHAIN_DIR": str(root / "tools"),
                    "QUIETDESK_ANDROID_TARGET_DIR": str(root / "target"),
                    "QUIETDESK_ANDROID_WORK_DIR": str(root / "work"),
                    "QUIETDESK_ANDROID_DIST_DIR": str(root / "dist"),
                }
                if system == "Darwin":
                    env["ANDROID_NDK_HOME"] = str(ndk)
                run = subprocess.run(["bash", "scripts/build-android.sh", "all"], cwd=ROOT, env=env,
                                     capture_output=True, text=True)
                self.assertEqual(run.returncode, 73, run.stderr)
                self.assertCountEqual((root / "calls").read_text().splitlines(),
                                      ["aarch64-linux-android29-clang", "x86_64-linux-android29-clang",
                                       "libquietdesk_account_helper.so", "libquietdesk_mobile_jni.so"] * 2)
                if system == "Linux":
                    (ndk / "source.properties").write_text("Pkg.Revision = 27.1.12297006\n")
                    wrong_revision = subprocess.run(["bash", "-eu", "-c", "source scripts/android-toolchain.sh"],
                                                    cwd=ROOT, env=env, capture_output=True, text=True)
                    self.assertNotEqual(wrong_revision.returncode, 0)
                    self.assertIn(NDK_VERSION, wrong_revision.stderr)


if __name__ == "__main__":
    unittest.main()
