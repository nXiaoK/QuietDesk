#!/usr/bin/env python3
"""Check a complete public checkout, or the exact files selected for release."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import stat
import subprocess
import tarfile
import tempfile
import zipfile

from version import ROOT, build_number, current, parse_version


PUBLIC_ROOT = "0ba75fd0e83b047283698e6e8eff60b41117a262"
TOP_LEVEL = set("""
    .github .gitignore AGENTS.md AUTHORS.md AppChecks Checks LICENSE Package.swift README.en.md README.md
    Resources Sources account account-helper android build-app.sh desktop docs examples ios linux protocol
    relay scripts version.json windows
""".split())
FORBIDDEN = set("""
    server migration admin .git work outputs dist .gradle target .cache .build node_modules __pycache__
    .idea .vscode .swiftpm .ds_store
""".split())
PRIVATE_FILE = re.compile(
    r"\.env(?:\..*)?|.*\.(?:p12|pfx|p8|pem|key|cer|crt|der|mobileprovision|provisionprofile|jks|keystore|"
    r"keychain-db|secrets|kdbx|db|sqlite3?|zip|tar|gz|tgz|dmg|ipa|apk|deb|exe|pyc)"
)
PRIVATE_CONTENT = re.compile(
    rb"quietdesk[/]server(?:/|\b)|server/(?:internal|web|deploy|go\.(?:sum|mod))\b|"
    rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\s+[A-Za-z0-9+/]{32,}", re.I
)
CACHE_PATHS = set("""
    work/toolchains/llvm-mingw-*-ucrt-macos-universal
    work/toolchains/cmake-*-macos-universal
    work/windows-build/openssl-mingw*-staged-*
    work/toolchains/android-ndk-r*
    !work/toolchains/android-ndk-r*.zip*
""".split())


def git(root, *args):
    return subprocess.check_output(["git", "--no-replace-objects", "-C", root, *args])


def check_path(name):
    parts = name.lower().split("/")
    if (name.split("/")[0] not in TOP_LEVEL or "\\" in name or any(ord(c) < 32 for c in name)
            or FORBIDDEN.intersection(parts) or PRIVATE_FILE.fullmatch(parts[-1])):
        raise ValueError(f"Unexpected public path: {name!r}")


def check_content(name, data):
    if PRIVATE_CONTENT.search(data):
        raise ValueError(f"Private module or signing material in {name}")
    if name.startswith(".github/workflows/"):
        if re.search(rb"quietdesk-(?:cloud|server)|account-server\.yml|server-image\.yml|outputs/server", data, re.I):
            raise ValueError(f"Private service dependency in {name}")
        for block in re.split(r"\n *- ", data.decode()):
            if "actions/cache@" in block:
                paths = re.search(r"(?m)^ +path: \|\n((?: +\S+\n)+)", block)
                if not paths or not set(paths[1].split()) <= CACHE_PATHS:
                    raise ValueError(f"Unexpected cache scope in {name}")
            if "Swatinem/rust-cache@" in block and not re.search(
                    r"(?m)^ +workspaces: windows -> \.\./work/(?:windows|android)-build/target$", block):
                raise ValueError(f"Unexpected Rust cache scope in {name}")


def check_history(root):
    if git(root, "rev-parse", "--is-shallow-repository").strip() != b"false":
        raise ValueError("Public history check requires fetch-depth: 0")
    if git(root, "rev-list", "--max-parents=0", "--all", "HEAD").decode().splitlines() != [PUBLIC_ROOT]:
        raise ValueError("Unexpected public history root")
    # Check both sides of merges and files deleted before HEAD. A single blob may have many names.
    fields = git(root, "log", "--all", "HEAD", "-m", "--full-history", "--root", "--no-renames",
                 "--format=", "--raw", "--no-abbrev", "--diff-filter=AMT", "-z").split(b"\0")
    objects = {}
    for index in range(0, len(fields) - 1, 2):
        _, mode, _, oid, _ = fields[index].split()
        name = fields[index + 1].decode()
        check_path(name)
        if mode not in {b"100644", b"100755"}:
            raise ValueError(f"Not a regular source file: {name}")
        objects.setdefault(oid, set()).add(name)
    with subprocess.Popen(["git", "--no-replace-objects", "-C", root, "cat-file", "--batch"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as reader:
        for oid, names in objects.items():
            reader.stdin.write(oid + b"\n")
            reader.stdin.flush()
            actual, kind, size = reader.stdout.readline().split()
            if actual != oid or kind != b"blob" or int(size) > 16 * 1024 * 1024:
                raise ValueError(f"Unexpected source object: {oid.decode()}")
            data = reader.stdout.read(int(size))
            if reader.stdout.read(1) != b"\n":
                raise ValueError("Truncated Git object")
            for name in names:
                check_content(name, data)
    if reader.returncode:
        raise ValueError("Git history scan failed")
    print(f"Verified {len(objects)} unique source blobs in public history")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def committed_files(root):
    # Reading a clean checkout also catches local filters that differ from the tag archive.
    if git(root, "status", "--porcelain", "--untracked-files=no"):
        raise ValueError("Public archives require an unchanged checkout")
    return {name: digest((root / name).read_bytes())
            for name in git(root, "ls-files", "-z").decode().split("\0") if name}


def verify_archive(path, prefix, expected):
    """Compare file sets and bytes without extracting any member, following links or trusting embedded hashes."""
    directories = {prefix}
    for name in expected:
        directories.update(f"{prefix}/{p}" for p in Path(name).parents if str(p) != ".")
    pending = {f"{prefix}/{name}": value for name, value in expected.items()}

    def verify(name, directory, regular, size, read):
        if directory and name in directories:
            directories.remove(name)
            return
        if not regular or name not in pending or size > 16 * 1024 * 1024 or digest(read()) != pending.pop(name):
            raise ValueError(f"Unexpected or changed member in {path.name}: {name!r}")

    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as bundle:
            for item in bundle.infolist():
                mode = stat.S_IFMT(item.external_attr >> 16)
                verify(item.filename.removesuffix("/"), item.is_dir() and mode in (0, stat.S_IFDIR),
                       not item.is_dir() and mode in (0, stat.S_IFREG), item.file_size, lambda: bundle.read(item))
    else:
        with tarfile.open(path) as bundle:
            for member in bundle:
                verify(member.name, member.isdir(), member.isfile(), member.size, lambda: bundle.extractfile(member).read())
    if pending:
        raise ValueError(f"Missing {next(iter(pending))} in {path.name}")
    print(f"Verified {len(expected)} files in {path.name}")


def verify_docker(path, version, revision, files):
    names = {"compose.image.yaml", "deploy.sh", "quietdesk-relay.sh", "README.md"}
    if path.name.endswith("-Docker.tar.gz"):
        names.update({"Dockerfile", ".dockerignore", "compose.yaml", "docker/entrypoint.sh", "docker/provision.sh",
                      "go.mod", "go.sum", "testdata/ticket-vectors.json", "testdata/replay.json"})
        names.update(name[6:] for name in files if name.startswith("relay/") and name.endswith(".go"))
    expected = {name: files["relay/" + name] for name in names}
    expected["LICENSE"] = files["LICENSE"]
    manifest = {"version": version, "protocol": 1, "revision": revision, "workingTreeDirty": False,
                "platforms": ["linux/amd64", "linux/arm64"], "sha256": dict(sorted(expected.items()))}
    expected["manifest.json"] = digest((json.dumps(manifest, indent=2) + "\n").encode())
    verify_archive(path, path.name.removesuffix(".tar.gz"), expected)


def allowed_asset(name, version, build):
    v = re.escape(version)
    return re.fullmatch(
        rf"QuietDesk-{v}-(?:Source\.zip|macOS-universal\.(?:dmg|zip)|"
        rf"macOS-universal-from-\d+\.\d+\.\d+-[1-9]\d*\.qdelta|Windows-(?:x64|arm64)(?:\.zip|-Setup\.exe)|"
        rf"iOS-unsigned\.ipa|Android-(?:arm64-v8a|universal)\.apk)|"
        rf"QuietDesk-Assist-{v}-Windows-(?:x64|arm64)\.zip|"
        rf"quietdesk-client_{v}-{build}_(?:amd64|arm64)\.deb(?:\.sha256)?|"
        rf"QuietDesk-Relay-{v}-(?:Docker(?:-Deploy)?|linux-(?:amd64|arm64))\.tar\.gz|"
        r"quietdesk-relay-(?:(?:linux|darwin)-(?:amd64|arm64)|windows-(?:amd64|arm64)\.exe|"
        r"image-linux-(?:amd64|arm64)\.tar\.gz)|"
        rf"SHA256SUMS(?:-{v}(?:-Windows|-iOS|-Android)?|-images)?\.txt|"
        r"QuietDesk-(?:(?:windows-|ios-|android-|linux-|relay-)?update\.json|candidate\.json|relay-version\.txt)",
        name, re.ASCII)


def check_package_paths(path):
    def check(name):
        parts = name.lower().split("/")
        if ("\\" in name or name.startswith("/") or ".." in parts or FORBIDDEN.intersection(parts)
                or re.search(r"quietdesk-(?:cloud|server)", name, re.I)):
            raise ValueError(f"Unexpected package member in {path.name}: {name!r}")

    if path.suffix in (".zip", ".apk", ".ipa"):
        with zipfile.ZipFile(path) as bundle:
            for item in bundle.infolist():
                check(item.filename)
    elif path.name.endswith(".tar.gz"):
        with tarfile.open(path) as bundle:
            for member in bundle:
                check(member.name)
    elif path.suffix in (".json", ".txt", ".sha256"):
        if path.stat().st_size > 4 * 1024 * 1024:
            raise ValueError(f"Oversized release metadata: {path.name}")
        check_content(path.name, path.read_bytes())


def check_assets(paths, root, version, build):
    files = None
    seen = set()
    for path in paths:
        if (path.name in seen or not allowed_asset(path.name, version, build) or path.is_symlink()
                or not path.is_file() or not path.stat().st_size):
            raise ValueError(f"Unexpected, duplicate or empty release file: {path.name!r}")
        seen.add(path.name)
        if path.name.endswith("-Source.zip"):
            files = files or committed_files(root)
            metadata = json.dumps({"version": version, "build": build}, indent=2) + "\n"
            verify_archive(path, "QuietDesk", {**files, "version.json": digest(metadata.encode())})
        elif "-Docker" in path.name:
            files = files or committed_files(root)
            verify_docker(path, version, git(root, "rev-parse", "HEAD").decode().strip(), files)
        else:
            check_package_paths(path)
    print(f"Checked {len(seen)} public release attachment names")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assets", nargs="+", type=Path)
    parser.add_argument("--version")
    parser.add_argument("--build", type=build_number)
    args = parser.parse_args()
    metadata = current()
    version, build = args.version or metadata["version"], args.build or metadata["build"]
    parse_version(version)
    if args.assets:
        check_assets(args.assets, ROOT, version, build)
        return
    check_history(ROOT)
    revision = git(ROOT, "rev-parse", "HEAD").decode().strip()
    (ROOT / "work").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / "work") as tmp:
        dest = Path(tmp)
        snapshot = dest / "tag-snapshot.tar"
        git(ROOT, "archive", "--format=tar", f"--output={snapshot}", "--prefix=QuietDesk/", revision)
        verify_archive(snapshot, "QuietDesk", committed_files(ROOT))
        source = dest / f"QuietDesk-{version}-Source.zip"
        runpy.run_path(str(ROOT / "scripts/package-app.py"))["write_source_archive"](ROOT, source, revision, version, build)
        package = runpy.run_path(str(ROOT / "scripts/package-relay.py"))["package_docker"]
        docker = [dest / package(ROOT, dest, version, revision, False, include_source=flag) for flag in (True, False)]
        check_assets([source, *docker], ROOT, version, build)


if __name__ == "__main__":
    main()
