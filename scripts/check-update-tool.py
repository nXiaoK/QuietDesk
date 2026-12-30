#!/usr/bin/env python3
"""Exercise update publishing with disposable keys and synthetic metadata only."""

import argparse
import base64
import json
import hashlib
import time
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile


def check_macos_delta(tool, fixture, metadata, run, secret):
    root = fixture / "macos-delta"
    releases = root / "releases"
    version_a, version_b = "0.8.0", "0.9.0"
    shared_resource = os.urandom(256 * 1024)
    bundles = []
    archives = []
    for version, build in ((version_a, 31), (version_b, 35)):
        folder = root / version
        app = folder / "QuietDesk.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Resources").mkdir()
        shutil.copy("/usr/bin/true", app / "Contents/MacOS/QuietDesk")
        (app / "Contents/Resources/data").write_bytes(shared_resource + version.encode())
        info = {**metadata, "CFBundleVersion": str(build), "CFBundleShortVersionString": version,
                "CFBundleExecutable": "QuietDesk", "CFBundlePackageType": "APPL"}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True, capture_output=True)
        archive = releases / f"v{version}" / f"QuietDesk-{version}-macOS-universal.zip"
        archive.parent.mkdir(parents=True)
        subprocess.run(["ditto", "-c", "-k", "--keepParent", app, archive], check=True)
        archives.append(archive)
        bundles.append(app)

    # The immediately preceding tag only updated another platform and carries an older macOS manifest.
    carried = releases / "v0.8.9/QuietDesk-update.json"
    carried.parent.mkdir()
    repo = "nXiaoK/QuietDesk"
    run("sign", "--app", bundles[0], "--archive", archives[0], "--tag", f"v{version_a}", "--repository", repo,
        "--out", carried, secret=secret)
    gh = root / "gh"
    gh.write_text("""#!/usr/bin/env python3
import os, pathlib, shutil, sys
args = sys.argv[1:]
assert args[:2] == ['release', 'download'] and args[args.index('--repo') + 1] == 'nXiaoK/QuietDesk'
source = pathlib.Path(os.environ['FIXTURE_RELEASES']) / args[2] / args[args.index('--pattern') + 1]
shutil.copyfile(source, args[args.index('--output') + 1])
""")
    gh.chmod(0o755)
    environment = {**os.environ, "FIXTURE_RELEASES": str(releases), "PATH": str(root) + os.pathsep + os.environ["PATH"]}
    script = Path(__file__).with_name("prepare-macos-delta.py")

    def prepare(work, stable_package=f"v{version_a}"):
        proc = subprocess.run(["python3", script, "--tool", tool, "--repository", repo, "--previous-tag", "v0.8.9", "--stable-package", stable_package,
                               "--metadata", bundles[1], "--archive", archives[1], "--work", work],
                              check=True, capture_output=True, text=True, env=environment)
        return proc.stdout.strip(), proc.stderr

    name, details = prepare(root / "prerelease-base", "v0.8.1")
    if name or "most recent stable" not in details:
        raise AssertionError("Unexpected prerelease or stale delta base accepted")
    name, details = prepare(root / "good")
    expected_name = f"QuietDesk-{version_b}-macOS-universal-from-{version_a}-31.qdelta"
    if name != expected_name:
        raise AssertionError(f"Could not publish a delta from the carried macOS build: {details}")
    patch = archives[1].with_name(name)
    manifest = archives[1].with_name("QuietDesk-update.json")
    sign = ("sign", "--app", bundles[1], "--archive", archives[1], "--tag", f"v{version_b}", "--repository", repo,
            "--out", manifest)
    run(*sign, "--delta", patch, succeeds=False, secret=secret)
    run(*sign, "--base-app", bundles[0], "--delta", patch, secret=secret)
    verify = ("verify", "--app", bundles[1], "--archive", archives[1], "--manifest", manifest)
    run(*verify, "--delta", patch)
    run(*verify, succeeds=False)
    patch.write_bytes(patch.read_bytes() + b"tampered")
    run(*verify, "--delta", patch, succeeds=False)
    patch.write_bytes(bytes(archives[1].stat().st_size))
    run(*sign, "--base-app", bundles[0], "--delta", patch, secret=secret, succeeds=False)
    archives[0].write_bytes(b"tampered")
    name, details = prepare(root / "bad-archive")
    if name or "signed size or SHA-256" not in details:
        raise AssertionError("Failed to reject an altered base archive before extraction")
    carried.write_text("{}")
    name, details = prepare(root / "bad-manifest")
    if name or "No verified macOS delta available" not in details:
        raise AssertionError("Failed to fall back on an unauthenticated base manifest")


def check_rollout(run, fixture, config, secret):
    def release(version, build):
        entry = ["--config", config, "--version", version, "--build", build]
        for arch in ("amd64", "arm64"):
            file = fixture / f"quietdesk-client_{version}-{build}_{arch}.deb"
            file.write_bytes(b"synthetic-deb-" + arch.encode())
            entry.extend([f"--{arch}-deb", file])
        path = fixture / f"{version}.manifest"
        run("sign-linux", *entry, "--out", path, secret=secret)
        run("verify-linux", *entry, "--manifest", path)
        file.write_bytes(b"changed")
        run("verify-linux", *entry, "--manifest", path, succeeds=False)
        return path, dict(version=version, build=build, manifestSHA256=hashlib.sha256(path.read_bytes()).hexdigest())

    base, fallback = release("0.8.5", 273)
    fresh, candidate = release("0.8.6", 274)
    now = int(time.time())
    policy = dict(schema=1, channel="stable", platform="linux", sequence=3, issuedAt=now-1,
                  expiresAt=now+300, paused=False, percent=25, blocked=[], candidate=candidate, fallback=fallback)
    raw = fixture / "policy"
    signed = fixture / "signed.json"
    args = ["sign-policy", "--config", config, "--policy", raw, "--candidate-manifest", fresh,
            "--fallback-manifest", base, "--out", signed]
    verify = ["verify-policy", "--config", config, "--policy", signed]
    for channel in ("stable", "beta"):
        raw.write_text(json.dumps(dict(policy, channel=channel)))
        run(*args, secret=secret)
        if json.loads(run(*verify)) != json.loads(raw.read_text()):
            raise AssertionError("Signed policy mismatch")
        forged = json.loads(signed.read_text())
        forged["payload"] = base64.b64encode(b"{}").decode()
        signed.write_text(json.dumps(forged))
        run(*verify, succeeds=False)
    # The input may have whitespace, but the final signed envelope must fit the client limit.
    raw.write_text(json.dumps(policy).ljust(55_000))
    run(*args, secret=secret)
    if signed.stat().st_size > 65_536 or json.loads(run(*verify)) != policy:
        raise AssertionError("Incorrect policy envelope size or content")
    original = signed.read_bytes()
    signed.write_bytes(original.ljust(65_537))
    run(*verify, succeeds=False)
    signed.write_bytes(original)
    for change in [dict(unrecognized="x" * 50_000), dict(platform="ios"), dict(channel="preview"), dict(percent=101), dict(sequence=0),
                   dict(expiresAt=now), dict(candidate=dict(candidate, manifestSHA256="0"*64)),
                   dict(fallback=candidate), dict(blocked=["0.8.6-test"])]:
        raw.write_text(json.dumps({**policy, **change}))
        run(*args, secret=secret, succeeds=False)


def check_manifest_target(run, fixture, config, secret, platform, manifest, succeeds=True):
    content = manifest.read_bytes()
    target = dict(version="0.8.0", build=31, manifestSHA256=hashlib.sha256(content).hexdigest())
    now = int(time.time())
    raw = fixture / "policy"
    signed = fixture / "approved.json"
    policy = dict(schema=1, channel="stable", platform=platform, sequence=1, issuedAt=now-1,
                  expiresAt=now+300, paused=False, percent=25, blocked=[], candidate=target)
    args = ["sign-policy", "--config", config, "--policy", raw, "--out", signed]
    raw.write_text(json.dumps(policy))
    run(*args, "--candidate-manifest", manifest, secret=secret, succeeds=succeeds)
    if succeeds:
        verified = run("verify-policy", "--config", config, "--policy", signed)
        if json.loads(verified) != policy:
            raise AssertionError("Wrong signed policy")


def check(tool, work):
    work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="quietdesk-update-key-") as keys_directory, tempfile.TemporaryDirectory(prefix="fixtures-", dir=work) as fixture_directory:
        keys = Path(keys_directory)
        fixture = Path(fixture_directory)
        known_secrets = []

        def run(*arguments, secret=None, succeeds=True):
            environment = dict(os.environ)
            environment.pop("QUIETDESK_UPDATE_SIGNING_KEY", None)
            if secret is not None:
                environment["QUIETDESK_UPDATE_SIGNING_KEY"] = secret
            result = subprocess.run([str(tool), *map(str, arguments)], capture_output=True, text=True, env=environment)
            output = result.stdout + result.stderr
            if any(value in output for value in known_secrets):
                raise AssertionError("Tool exposed a signing key")
            if (result.returncode == 0) != succeeds:
                raise AssertionError(f"Unexpected exit status for {arguments[0]}: {output}")
            return result.stdout

        def sign_with_build(*arguments):
            position = arguments.index("--build") + 1
            for number, accepted in [("2147483648", False), ("2147483647", True), ("31", True)]:
                args = list(arguments)
                args[position] = number
                run(*args, secret=known_secrets[0], succeeds=accepted)

        public_keys = []
        for name in ("signing", "wrong"):
            path = keys / name
            output = run("generate-key", "--out", path)
            public_keys.append(json.loads(output))
            if stat.S_IMODE(path.stat().st_mode) != 0o600:
                raise AssertionError("Generated private key permissions are not 0600")
            known_secrets.append(path.read_text().strip())
            if known_secrets[-1] in output or set(public_keys[-1]) != {"id", "key"}:
                raise AssertionError("Key generation output was not limited to the public key and ID")
        root = Path(__file__).resolve().parents[1]
        rejected_path = root / "work" / "rejected-update-key"
        run("generate-key", "--out", rejected_path, succeeds=False)
        if rejected_path.exists():
            raise AssertionError("Generated a private key inside the repository")
        config = fixture / "feed.json"
        config.write_text(json.dumps({"publicKeys": []}))
        run("check-key", "--config", config, succeeds=False)
        run("check-key", "--config", config, secret=known_secrets[0], succeeds=False)
        config.write_text(json.dumps({"publicKeys": [public_keys[0]]}))
        run("check-key", "--config", config, succeeds=False)
        run("check-key", "--config", config, secret=known_secrets[1], succeeds=False)
        run("check-key", "--config", config, secret=known_secrets[0])
        check_rollout(run, fixture, config, known_secrets[0])
        app = fixture / "QuietDesk.app"
        (app / "Contents").mkdir(parents=True)
        metadata = {"CFBundleIdentifier": "local.quietdesk.checks.updater", "CFBundleShortVersionString": "0.8.0",
                    "CFBundleVersion": "31", "LSMinimumSystemVersion": "14.0", "QuietDeskBuildRevision": "",
                    "QuietDeskUpdateFeedURL": "http://127.0.0.1:1/QuietDesk-update.json", "QuietDeskUpdatePublicKeys": [public_keys[0]]}
        plist = app / "Contents/Info.plist"
        plist.write_bytes(plistlib.dumps(metadata))
        archive = fixture / "QuietDesk-0.8.0-macOS-universal.zip"
        archive.write_bytes(b"Synthetic archive bytes for release-signing checks\n")
        notes = fixture / "notes.txt"
        notes.write_text("说" * 4_100)
        manifest = fixture / "QuietDesk-update.json"
        for version, accepted in [("2147483648", False), ("2147483647", True), ("31", True)]:
            plist.write_bytes(plistlib.dumps(dict(metadata, CFBundleVersion=version)))
            run("sign", "--app", app, "--archive", archive, "--tag", "v0.8.0", "--repository", "nXiaoK/QuietDesk",
                "--notes-file", notes, "--out", manifest, secret=known_secrets[0], succeeds=accepted)
        verify_arguments = ("verify", "--app", app, "--archive", archive, "--manifest", manifest)
        run(*verify_arguments)
        # This is a validly signed preview bundle. It must never authorize a production update.
        check_manifest_target(run, fixture, config, known_secrets[0], "macos", manifest, succeeds=False)
        plist.write_bytes(plistlib.dumps(dict(metadata, CFBundleIdentifier="local.quietdesk.app")))
        production = fixture / "production.json"
        run("sign", "--app", app, "--archive", archive, "--tag", "v0.8.0", "--repository", "nXiaoK/QuietDesk",
            "--out", production, secret=known_secrets[0])
        check_manifest_target(run, fixture, config, known_secrets[0], "macos", production)
        plist.write_bytes(plistlib.dumps(metadata))
        original = manifest.read_bytes()
        envelope = json.loads(original)
        payload = json.loads(base64.b64decode(envelope["payload"]))
        if len(payload["notes"]) != 4_000:
            raise AssertionError("Release notes were not limited to 4000 characters")
        payload["build"] += 1
        envelope["payload"] = base64.b64encode(json.dumps(payload).encode()).decode()
        manifest.write_text(json.dumps(envelope))
        run(*verify_arguments, succeeds=False)
        manifest.write_bytes(original)
        archive.write_bytes(archive.read_bytes() + b"tampered")
        run(*verify_arguments, succeeds=False)
        archive.write_bytes(b"Synthetic archive bytes for release-signing checks\n")
        metadata["CFBundleVersion"] = "32"
        plist.write_bytes(plistlib.dumps(metadata))
        run(*verify_arguments, succeeds=False)
        check_macos_delta(tool, fixture, metadata, run, known_secrets[0])

        win_config = fixture / "win-feed.json"
        win_config.write_text(
            json.dumps(
                {
                    "feedURL": "https://github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json",
                    "publicKeys": [public_keys[0]],
                }
            )
        )
        x64_zip = fixture / "QuietDesk-0.8.0-Windows-x64.zip"
        x64_setup = fixture / "QuietDesk-0.8.0-Windows-x64-Setup.exe"
        arm64_zip = fixture / "QuietDesk-0.8.0-Windows-arm64.zip"
        arm64_setup = fixture / "QuietDesk-0.8.0-Windows-arm64-Setup.exe"
        x64_zip.write_bytes(b"Synthetic Windows x64 portable zip\n")
        x64_setup.write_bytes(b"Synthetic Windows x64 setup exe\n")
        arm64_zip.write_bytes(b"Synthetic Windows arm64 portable zip\n")
        arm64_setup.write_bytes(b"Synthetic Windows arm64 setup exe\n")
        win_manifest = fixture / "QuietDesk-windows-update.json"
        sign_with_build(
            "sign-windows",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--revision", "a" * 40,
            "--tag", "v0.8.0",
            "--repository", "nXiaoK/QuietDesk",
            "--x64-zip", x64_zip,
            "--x64-installer", x64_setup,
            "--arm64-zip", arm64_zip,
            "--arm64-installer", arm64_setup,
            "--notes-file", notes,
            "--out", win_manifest,
        )
        win_verify = (
            "verify-windows",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--revision", "a" * 40,
            "--repository", "nXiaoK/QuietDesk",
            "--x64-zip", x64_zip,
            "--x64-installer", x64_setup,
            "--arm64-zip", arm64_zip,
            "--arm64-installer", arm64_setup,
            "--manifest", win_manifest,
        )
        run(*win_verify)
        check_manifest_target(run, fixture, config, known_secrets[0], "windows", win_manifest)
        # Missing installer when --require-installers defaults to true must fail.
        run(
            "sign-windows",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--tag", "v0.8.0",
            "--repository", "nXiaoK/QuietDesk",
            "--x64-zip", x64_zip,
            "--arm64-zip", arm64_zip,
            "--out", fixture / "rejected-win.json",
            secret=known_secrets[0],
            succeeds=False,
        )
        arm64_setup.write_bytes(arm64_setup.read_bytes() + b"tampered")
        run(*win_verify, succeeds=False)

        ios_ipa = fixture / "QuietDesk-0.8.0-iOS-unsigned.ipa"
        ios_ipa.write_bytes(b"PK\x03\x04Synthetic iOS unsigned IPA\n")
        ios_manifest = fixture / "QuietDesk-ios-update.json"
        sign_with_build(
            "sign-ios",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--revision", "b" * 40,
            "--tag", "v0.8.0",
            "--repository", "nXiaoK/QuietDesk",
            "--ipa", ios_ipa,
            "--notes-file", notes,
            "--out", ios_manifest,
        )
        ios_verify = (
            "verify-ios",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--repository", "nXiaoK/QuietDesk",
            "--ipa", ios_ipa,
            "--manifest", ios_manifest,
        )
        run(*ios_verify)
        check_manifest_target(run, fixture, config, known_secrets[0], "ios", ios_manifest)

        and_arm64 = fixture / "QuietDesk-0.8.0-Android-arm64-v8a.apk"
        and_uni = fixture / "QuietDesk-0.8.0-Android-universal.apk"
        and_arm64.write_bytes(b"PK\x03\x04Synthetic Android arm64 APK\n")
        and_uni.write_bytes(b"PK\x03\x04Synthetic Android universal APK\n")
        and_manifest = fixture / "QuietDesk-android-update.json"
        sign_with_build(
            "sign-android",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--revision", "c" * 40,
            "--tag", "v0.8.0",
            "--repository", "nXiaoK/QuietDesk",
            "--arm64-apk", and_arm64,
            "--universal-apk", and_uni,
            "--notes-file", notes,
            "--out", and_manifest,
        )
        for value in ("bad", "", " 29", "+29", "029", "20", "100"):
            run("sign-android", "--config", win_config, "--version", "0.8.0", "--build", "31",
                "--tag", "v0.8.0", "--repository", "nXiaoK/QuietDesk", "--arm64-apk", and_arm64,
                "--universal-apk", and_uni, "--min-sdk", value, "--out", fixture / "invalid-sdk.json",
                secret=known_secrets[0], succeeds=False)
        and_verify = (
            "verify-android",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--repository", "nXiaoK/QuietDesk",
            "--arm64-apk", and_arm64,
            "--universal-apk", and_uni,
            "--manifest", and_manifest,
        )
        run(*and_verify)
        check_manifest_target(run, fixture, config, known_secrets[0], "android", and_manifest)
        # Cross-OS domain separation: iOS manifest must fail verify-android and vice versa.
        run(
            "verify-android",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--repository", "nXiaoK/QuietDesk",
            "--arm64-apk", and_arm64,
            "--universal-apk", and_uni,
            "--manifest", ios_manifest,
            succeeds=False,
        )
        run(
            "verify-ios",
            "--config", win_config,
            "--version", "0.8.0",
            "--build", "31",
            "--repository", "nXiaoK/QuietDesk",
            "--ipa", ios_ipa,
            "--manifest", and_manifest,
            succeeds=False,
        )
        and_arm64.write_bytes(and_arm64.read_bytes() + b"tampered")
        run(*and_verify, succeeds=False)
    print("Update publishing checks passed (temporary keys, synthetic metadata).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tool", type=Path, required=True)
    parser.add_argument("--work", type=Path, required=True)
    arguments = parser.parse_args()
    check(arguments.tool.resolve(), arguments.work.resolve())


if __name__ == "__main__":
    main()
