#!/usr/bin/env python3
"""Produce an optional release delta from the last signed macOS update."""

import argparse
import filecmp
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys


def release_attributes(path):
    # Download, privacy and compression metadata reflect the local machine.
    local = {"com.apple.quarantine", "com.apple.provenance", "com.apple.macl", "com.apple.decmpfs"}
    names = subprocess.check_output(["/usr/bin/xattr", "-s", path], text=True).splitlines()
    return {name: subprocess.check_output(["/usr/bin/xattr", "-p", "-s", "-x", name, path])
            for name in names if name not in local}


def verify_trees(expected, actual):
    expected_paths = {path.relative_to(expected) for path in expected.rglob("*")}
    actual_paths = {path.relative_to(actual) for path in actual.rglob("*")}
    if expected_paths != actual_paths:
        raise ValueError("Reconstructed app contains a different set of paths")
    for path in expected_paths | {Path(".")}:
        left, right = expected / path, actual / path
        mode = left.lstat().st_mode
        if mode != right.lstat().st_mode:
            raise ValueError(f"Reconstructed app has different permissions or type at {path}")
        if stat.S_ISREG(mode) and not filecmp.cmp(left, right, shallow=False):
            raise ValueError(f"Reconstructed app has different content at {path}")
        if stat.S_ISLNK(mode) and left.readlink() != right.readlink():
            raise ValueError(f"Reconstructed app has a different symlink at {path}")
        if release_attributes(left) != release_attributes(right):
            raise ValueError(f"Reconstructed app has different extended attributes at {path}")


def prepare(args):
    work = args.work
    work.mkdir(parents=True)
    prior = work / "QuietDesk-update.json"
    tool = str(args.tool)

    def download(tag, asset, destination):
        subprocess.run(["gh", "release", "download", tag, "--repo", args.repository,
                        "--pattern", asset, "--output", destination], check=True, stdout=sys.stderr)

    download(args.previous_tag, prior.name, prior)
    # delta-base validates the signature using the target app's trusted keys, the build ordering,
    # and the exact repository, version tag and full Universal archive path before any ZIP download.
    previous = json.loads(subprocess.check_output([tool, "delta-base", "--app", args.metadata, "--manifest", prior]))
    version, build = previous["version"], previous["build"]
    if f"v{version}" != args.stable_package:
        raise ValueError("Delta base is not the most recent stable macOS package")
    old_archive = work / f"QuietDesk-{version}-macOS-universal.zip"
    download(f"v{version}", old_archive.name, old_archive)
    expected = previous["archive"]
    if old_archive.stat().st_size != expected["size"] or hashlib.sha256(old_archive.read_bytes()).hexdigest() != expected["sha256"]:
        raise ValueError("Previous archive differs from its signed size or SHA-256")

    base_app = work / "base/QuietDesk.app"
    target_app = work / "target/QuietDesk.app"
    for archive, app in ((old_archive, base_app), (args.archive, target_app)):
        app.parent.mkdir()
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, app.parent], check=True, stdout=sys.stderr)
    base_info = plistlib.loads((base_app / "Contents/Info.plist").read_bytes())
    if (base_info["CFBundleIdentifier"], base_info["CFBundleShortVersionString"], base_info["CFBundleVersion"]) != (
            previous["bundleIdentifier"], version, str(build)):
        raise ValueError("Previous app metadata differs from its signed manifest")

    target_info = plistlib.loads((target_app / "Contents/Info.plist").read_bytes())
    patch = work / f"QuietDesk-{target_info['CFBundleShortVersionString']}-macOS-universal-from-{version}-{build}.qdelta"
    reconstructed = work / "reconstructed/QuietDesk.app"
    reconstructed.parent.mkdir()
    subprocess.run([tool, "create-delta", "--base-app", base_app, "--app", target_app, "--out", patch,
                    "--reconstructed", reconstructed], check=True, stdout=sys.stderr)
    if patch.stat().st_size >= args.archive.stat().st_size:
        print("Delta is not smaller than the full ZIP, publishing the ZIP alone.", file=sys.stderr)
        return None
    verify_trees(target_app, reconstructed)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", reconstructed], check=True, stdout=sys.stderr)
    destination = args.archive.parent / patch.name
    shutil.copyfile(patch, destination)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tool", required=True, type=Path)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--previous-tag", required=True)
    parser.add_argument("--stable-package", required=True)
    parser.add_argument("--metadata", required=True, type=Path)
    parser.add_argument("--archive", required=True, type=Path)
    parser.add_argument("--work", required=True, type=Path)
    args = parser.parse_args()
    if not args.previous_tag:
        return
    try:
        patch = prepare(args)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, plistlib.InvalidFileException) as error:
        print(f"::warning::No verified macOS delta available. Publishing the full ZIP. {error}", file=sys.stderr)
        return
    if patch:
        print(patch.name)


if __name__ == "__main__":
    main()
