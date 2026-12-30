#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

arch="${1:-x64}"
case "$arch" in
    x64) assist_target=x86_64-pc-windows-gnullvm; go_arch=amd64; machine=x86-64 ;;
    arm64) assist_target=aarch64-pc-windows-gnullvm; go_arch=arm64; machine=Aarch64 ;;
    *) echo "Usage: $0 [x64|arm64]" >&2; exit 2 ;;
esac

source scripts/windows-toolchain.sh
quietdesk_windows_release_paths "$arch"
version="${QUIETDESK_VERSION:-$(python3 scripts/version.py current | head -1)}"
output="${QUIETDESK_WINDOWS_ASSIST_DIST_DIR:-$PWD/outputs/windows-assist}"
mkdir -p "$output" work
output="$(cd "$output" && pwd)"
stage="$(mktemp -d "$PWD/work/windows-assist.XXXXXX")"
publish="$(mktemp -d "$output/.assist-publish.XXXXXX")"
trap 'rm -rf "$stage" "$publish"' EXIT

python3 - "$assist_target" "$stage" <<'PY_BUILD'
import fcntl
import os
import pathlib
import shutil
import subprocess
import sys

target, staging = sys.argv[1:]
cache = pathlib.Path(os.environ["CARGO_TARGET_DIR"])
with (cache / f".quietdesk-assist-{target}.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    subprocess.run(["cargo", "build", "--locked", "--release", "--target", target,
                    "-p", "quietdesk-app", "--features", "portable-assistance", "--bin", "QuietDeskAssist"],
                   cwd="windows", check=True)
    shutil.copy2(cache / target / "release" / "QuietDeskAssist.exe", pathlib.Path(staging) / "QuietDeskAssist.exe")
PY_BUILD
(cd account && CGO_ENABLED=0 GOOS=windows GOARCH="$go_arch" go build -trimpath -ldflags="-s -w" -o "$stage/QuietDeskAssistKernel.exe" ./cmd/quietdesk-assist-guest)
file "$stage/QuietDeskAssist.exe" | grep -q "PE32+ executable (GUI) $machine"
file "$stage/QuietDeskAssistKernel.exe" | grep -q "PE32+ executable (console) $machine"
quietdesk_verify_windows_paths "$stage/QuietDeskAssist.exe" "$stage/QuietDeskAssistKernel.exe"
cp LICENSE windows/licenses/THIRD-PARTY-OPUS.txt account/THIRD-PARTY.md "$stage/"
files=(QuietDeskAssist.exe QuietDeskAssistKernel.exe LICENSE THIRD-PARTY-OPUS.txt THIRD-PARTY.md)
name="QuietDesk-Assist-$version-Windows-$arch.zip"
(cd "$stage" && zip -q -X "$publish/$name" "${files[@]}")
unzip -tq "$publish/$name"
(cd "$publish" && shasum -a 256 "$name" | tee "$name.sha256")
mv -f "$publish/$name" "$output/$name"
mv -f "$publish/$name.sha256" "$output/$name.sha256"
