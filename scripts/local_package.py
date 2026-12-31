#!/usr/bin/env python3
"""Build individual QuietDesk packages locally. No GitHub credentials or uploads."""
import argparse
import gzip
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
import zipfile

from candidate import digest
from version import ROOT, configuration, git, plan_release

PARTS = ("macos", "windows", "ios", "android", "linux-amd64", "linux-arm64", "relay", "relay-images")
WORK = ROOT / "work/local-package"
OUTPUT = ROOT / "outputs/local"
RECEIPT = "package.json"


def metadata(candidate):
    if git(ROOT, "status", "--porcelain", "--untracked-files=normal"):
        raise ValueError("Commit or isolate local changes before packaging")
    revision = git(ROOT, "rev-parse", "HEAD")
    if candidate:
        if git(ROOT, "rev-parse", "--is-shallow-repository") != "false":
            raise ValueError("Candidate builds require full history and all release tags")
        plan = plan_release(ROOT, "auto", "0", 1)
        if plan["reused"]:
            raise ValueError("Unexpected reserved version")
    else:
        plan = configuration(ROOT)
    return dict(version=plan["version"], build=plan["build"], revision=revision,
                mode="candidate" if candidate else "preview")


def destination(meta):
    return OUTPUT / f"{meta['mode']}-{meta['version']}-{meta['build']}-{meta['revision'][:12]}"


def files_for(meta):
    """Package checksum file and exact files covered by it."""
    v = meta["version"]
    prefix = f"QuietDesk-{v}-"
    deb = f"quietdesk-client_{v}-{meta['build']}_"
    return {
        "macos": (f"SHA256SUMS-{v}.txt", [prefix + suffix for suffix in
                  ("macOS-universal.dmg", "macOS-universal.zip", "Source.zip")]),
        "windows": (f"SHA256SUMS-{v}-Windows.txt",
                    [prefix + f"Windows-{arch}{suffix}" for arch in ("x64", "arm64")
                     for suffix in (".zip", "-Setup.exe")]),
        "ios": (f"SHA256SUMS-{v}-iOS.txt", [prefix + "iOS-unsigned.ipa"]),
        "android": (f"SHA256SUMS-{v}-Android.txt",
                    [prefix + f"Android-{abi}.apk" for abi in ("arm64-v8a", "universal")]),
        **{f"linux-{arch}": (deb + arch + ".deb.sha256", [deb + arch + ".deb"])
           for arch in ("amd64", "arm64")},
        "relay": ("SHA256SUMS.txt",
                  [f"QuietDesk-Relay-{v}-{name}.tar.gz" for name in
                   ("Docker", "Docker-Deploy", "linux-amd64", "linux-arm64")] +
                  [f"quietdesk-relay-{system}-{arch}" + (".exe" if system == "windows" else "")
                   for system in ("linux", "darwin", "windows") for arch in ("amd64", "arm64")]),
        "relay-images": ("SHA256SUMS-images.txt",
                         [f"quietdesk-relay-image-linux-{arch}.tar.gz" for arch in ("amd64", "arm64")]),
    }


def checked(meta, part, folder):
    table, files = files_for(meta)[part]
    paths = [folder / name for name in [table, *files]]
    if folder.is_symlink() or any(p.is_symlink() or not p.is_file() or not p.stat().st_size for p in paths):
        raise ValueError(f"Missing, empty or linked {part} asset")
    hashes = {p.name: digest(p) for p in paths}
    lines = paths[0].read_text().splitlines()
    expected = {hashes[name][7:] + "  " + name for name in files}
    if len(lines) != len(expected) or set(lines) != expected:
        raise ValueError(f"{part} checksum list does not match the expected packages")
    for path in paths:
        if path.suffix in (".zip", ".apk", ".ipa"):
            with zipfile.ZipFile(path) as archive:
                if archive.testzip() is not None:
                    raise ValueError(f"Corrupt ZIP file: {path.name}")
                if path.suffix == ".ipa":
                    info = plistlib.loads(archive.read("Payload/QuietDeskMobile.app/Info.plist"))
                    if (info["CFBundleIdentifier"] != "local.quietdesk.mobile"
                            or info["CFBundleShortVersionString"] != meta["version"]
                            or info["CFBundleVersion"] != str(meta["build"])):
                        raise ValueError("Unexpected iOS app identity or version")
                if path.name.endswith("-macOS-universal.zip"):
                    info = plistlib.loads(archive.read("QuietDesk.app/Contents/Info.plist"))
                    bundle = "local.quietdesk.app" if meta["mode"] == "candidate" else "local.quietdesk.checks.package"
                    if (info["CFBundleIdentifier"] != bundle or info["QuietDeskBuildRevision"] != meta["revision"]
                            or info["CFBundleShortVersionString"] != meta["version"]
                            or info["CFBundleVersion"] != str(meta["build"])):
                        raise ValueError("Unexpected macOS app identity or version")
    return dict(**meta, part=part, files=hashes)


def run(args, env, capture=False):
    return subprocess.run(args, cwd=ROOT, env=env, check=True, text=True,
                          stdout=subprocess.PIPE if capture else None).stdout


def build_environment(meta, part):
    env = {k: v for k, v in os.environ.items()
           if k not in ("GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
                        "NPM_TOKEN", "NODE_AUTH_TOKEN", "SIGNING_IDENTITY") and
           (not k.startswith("QUIETDESK_") or k in {
               "QUIETDESK_SWIFT_JOBS", "QUIETDESK_WINDOWS_TOOLCHAIN_DIR", "QUIETDESK_WINDOWS_TARGET_DIR",
               "QUIETDESK_ANDROID_TOOLCHAIN_DIR", "QUIETDESK_ANDROID_TARGET_DIR",
               "QUIETDESK_ANDROID_BUILD_TOOLS", "QUIETDESK_ANDROID_PLATFORM", "QUIETDESK_RELAY_GO_CACHE"})}
    env.update(QUIETDESK_VERSION=meta["version"], QUIETDESK_BUILD_NUMBER=str(meta["build"]),
               PYTHONDONTWRITEBYTECODE="1")
    if part not in ("macos", "android"):
        return env
    if meta["mode"] == "preview":
        env.update(QUIETDESK_ADHOC_SIGNING="1", QUIETDESK_SIGNING_CONFIG=os.devnull,
                   QUIETDESK_BUNDLE_IDENTIFIER="local.quietdesk.checks.package",
                   QUIETDESK_ANDROID_APPLICATION_ID="local.quietdesk.checks.package")
        return env
    if part == "macos":
        names = ("SIGNING_IDENTITY", "QUIETDESK_SIGNING_CONFIG", "QUIETDESK_SIGNING_LEAF_SHA1")
        env["QUIETDESK_REQUIRE_CERT"] = "1"
        pin, length = names[-1], 40
    else:
        names = ("QUIETDESK_ANDROID_KEYSTORE", "QUIETDESK_ANDROID_KEYSTORE_PASS",
                 "QUIETDESK_ANDROID_KEY_ALIAS", "QUIETDESK_ANDROID_SIGNING_CERT_SHA256")
        if not all(os.environ.get(k) for k in names[:2]):
            raise ValueError("Android candidates require an external keystore and its password")
        pin, length = names[-1], 64
    env.update({k: os.environ[k] for k in names if k in os.environ})
    if not re.fullmatch("[0-9a-fA-F]{%d}" % length, env.get(pin, "").replace(":", "")):
        raise ValueError(f"Missing or invalid signing pin: {pin}")
    for name in ("QUIETDESK_SIGNING_CONFIG", "QUIETDESK_ANDROID_KEYSTORE"):
        if env.get(name):
            path = Path(env[name])
            if not path.is_absolute() or path.resolve().is_relative_to(ROOT):
                raise ValueError("Signing materials require absolute paths outside the repository")
            if not path.is_file():
                raise ValueError(f"Missing signing material for {name}")
            env[name] = str(path.resolve(strict=True))
    return env


def images(output, env):
    names = []
    for arch in ("amd64", "arm64"):
        tag = "quietdesk-relay-local:" + uuid.uuid4().hex
        platform = "linux/" + arch
        raw = output / f"quietdesk-relay-image-linux-{arch}.tar"
        run(["docker", "buildx", "build", "--platform", platform, "--provenance=false",
             "--build-arg", "RELAY_VERSION=" + env["QUIETDESK_VERSION"],
             "--label", "org.opencontainers.image.revision=" + git(ROOT, "rev-parse", "HEAD"), "--tag", tag,
             "--output", f"type=docker,dest={raw}", "relay"], env)
        run(["docker", "load", "--input", raw], env)
        try:
            actual = run(["docker", "image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", tag], env, True)
            result = run(["docker", "run", "--rm", "--pull", "never", "--network", "none", "--platform", platform,
                          "--entrypoint", "/usr/local/bin/quietdesk-relay", tag, "--version"], env, True)
            if actual.strip() != platform or result.strip() != env["QUIETDESK_VERSION"]:
                raise ValueError("Unexpected relay image architecture or version")
        finally:
            run(["docker", "image", "rm", tag], env)
        archive = raw.with_suffix(".tar.gz")
        with raw.open("rb") as src, gzip.open(archive, "wb", compresslevel=1) as dst:
            shutil.copyfileobj(src, dst)
        names.append(digest(archive)[7:] + "  " + archive.name + "\n")
    (output / "SHA256SUMS-images.txt").write_text("".join(names))


def build(meta, part, output):
    env = build_environment(meta, part)
    if part == "macos":
        env.update(QUIETDESK_DIST_DIR=str(output), QUIETDESK_BUILD_DIR=str(WORK / "mac-build"))
        run(["./build-app.sh", "universal"], env)
        app = output / "QuietDesk.app"
        for path in ("MacOS/QuietDesk", "Helpers/QuietDeskAccountHelper", "Helpers/QuietDeskWorkspace"):
            run(["xcrun", "lipo", app / "Contents" / path, "-verify_arch", "arm64", "x86_64"], env)
        run(["codesign", "--verify", "--deep", "--strict", "--all-architectures", app], env)
        run([sys.executable, "scripts/package-app.py"], env)
    elif part == "windows":
        env["QUIETDESK_WINDOWS_DIST_DIR"] = str(output)
        run(["./scripts/build-windows.sh", "all"], env)
        run([sys.executable, "scripts/package-windows-installer.py", "--dist-dir", output], env)
    elif part in ("ios", "android", "relay"):
        env[f"QUIETDESK_{part.upper()}_DIST_DIR"] = str(output)
        if part == "android":
            env["QUIETDESK_ANDROID_WORK_DIR"] = str(WORK / ("android-" + meta["mode"]))
        run([f"./scripts/build-{part}.sh"] + (["ipa"] if part == "ios" else []), env)
    elif part == "relay-images":
        images(output, env)
    else:
        env["QUIETDESK_LINUX_DIST_DIR"] = str(output)
        run(["./scripts/build-linux-client.sh", part.split("-")[1]], env)


def package(meta, part):
    dest = destination(meta) / part
    for folder in (WORK.parent, WORK, OUTPUT.parent, OUTPUT, dest.parent):
        if folder.is_symlink():
            raise ValueError(f"Linked packaging directory: {folder}")
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(f"Move the existing package before rebuilding: {dest}")
    WORK.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=WORK, prefix=part + "-") as temp:
        stage = Path(temp)
        build(meta, part, stage)
        if metadata(meta["mode"] == "candidate") != meta:
            raise ValueError("Source revision or version changed during packaging")
        record = checked(meta, part, stage)
        files = [stage / name for name in record["files"]]
        run([sys.executable, "scripts/check-public-archive.py", "--version", meta["version"],
             "--build", str(meta["build"]), "--assets", *files], build_environment(meta, "audit"))
        bundle = stage / "checked"
        bundle.mkdir()
        for path in files:
            path.rename(bundle / path.name)
        (bundle / RECEIPT).write_text(json.dumps(record, sort_keys=True, indent=2) + "\n")
        dest.parent.mkdir(parents=True, exist_ok=True)
        bundle.rename(dest)
    print(dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("parts", nargs="+", choices=PARTS)
    parser.add_argument("--candidate", action="store_true", help="Use next release metadata and require signing pins")
    args = parser.parse_args()
    os.umask(0o077)
    os.environ.pop("QUIETDESK_UPDATE_SIGNING_KEY", None)
    if not args.candidate:
        for name in ("SIGNING_IDENTITY", "QUIETDESK_SIGNING_CONFIG", "QUIETDESK_ANDROID_KEYSTORE_PASS",
                     "QUIETDESK_ANDROID_KEYSTORE", "QUIETDESK_ANDROID_KEY_ALIAS"):
            os.environ.pop(name, None)
    try:
        meta = metadata(args.candidate)
        for item in dict.fromkeys(args.parts):
            package(meta, item)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Local build stopped: {error}\n")
