#!/usr/bin/env python3
"""Package standalone Developer ID downloads using the Apple notarization service."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

from version import ROOT, build_number, parse_version


def run(*args, capture=False):
    return subprocess.run(
        args, check=True, text=True, stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
    ).stdout


def submit_and_staple(submission, target, credentials):
    result = json.loads(run(
        "xcrun", "notarytool", "submit", submission, *credentials,
        "--output-format", "json", capture=True,
    ))
    submission_id = result["id"]
    print(f"Submitted {submission.name} for notarization: {submission_id}", flush=True)
    result = json.loads(run(
        "xcrun", "notarytool", "wait", submission_id, *credentials,
        "--timeout", "20m", "--output-format", "json", capture=True,
    ))
    print(f"Notarization {submission_id}: {result.get('status')}", flush=True)
    if result.get("status") != "Accepted":
        raise ValueError(f"Apple did not accept {submission.name}")
    run("xcrun", "stapler", "staple", target)
    run("xcrun", "stapler", "validate", target)


def verify_signature(path, identifier, leaf, architectures, *, bundle=False):
    requirement = (
        f'identifier "{identifier}" and anchor apple generic and certificate leaf = H"{leaf}"'
        ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    )
    verify_args = ("--deep",) if bundle else ()
    run("codesign", "--verify", "--strict", *verify_args, f"-R={requirement}", path)
    for architecture in architectures or (None,):
        arch_args = ("--arch", architecture) if architecture else ()
        details = run("codesign", "--display", "--verbose=4", *arch_args, path, capture=True)
        if not re.search(r"^Timestamp=.+", details, re.MULTILINE):
            raise ValueError(f"Missing secure timestamp for {path.name} ({architecture or 'disk image'})")
        if architecture and not re.search(r"^CodeDirectory .*flags=\S*\(.*\bruntime\b", details, re.MULTILINE):
            raise ValueError(f"Missing hardened runtime for {path.name} ({architecture})")


def package(app_source, output, version, build, revision, leaf, credentials):
    assist = app_source.name == "QuietDeskAssist.app"
    if not assist and app_source.name != "QuietDesk.app":
        raise ValueError("Unexpected macOS application name")
    name = "QuietDeskAssist" if assist else "QuietDesk"
    identifier = "local.quietdesk.assist" if assist else "local.quietdesk.app"
    helper_identities = ({"QuietDeskAssistKernel": "local.quietdesk.assist.kernel"} if assist else {
        "QuietDeskAccountHelper": "local.quietdesk.accounthelper",
        "QuietDeskWorkspace": "local.quietdesk.workspace",
    })
    filename = f"{name}-{version}-macOS-universal-notarized"
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".notarize-", dir=output) as temporary:
        stage = Path(temporary)
        volume = stage / "volume"
        volume.mkdir()
        app = volume / app_source.name
        run("ditto", app_source, app)
        plist = app / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        if (info["CFBundleIdentifier"], info["CFBundleExecutable"],
            info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (identifier, name, version, str(build)):
            raise ValueError("Unexpected bundle identifier, executable or version")
        if not assist:
            if info.get("QuietDeskBuildRevision") != revision:
                raise ValueError("Unexpected build revision")
            # The default feed distributes the original signing identity.
            info["QuietDeskUpdateFeedURL"] = ""
            info["QuietDeskUpdatePublicKeys"] = []
            plist.write_bytes(plistlib.dumps(info))

        helpers = {app / "Contents/Helpers" / binary: code_id for binary, code_id in helper_identities.items()}
        architectures = ("arm64", "x86_64")
        for binary in (app / "Contents/MacOS" / name, *helpers):
            if set(run("xcrun", "lipo", "-archs", binary, capture=True).split()) != set(architectures):
                raise ValueError(f"{binary.name} must be Universal")
        sign = ("codesign", "--force", "--timestamp", "--sign", leaf)
        for helper, code_id in helpers.items():
            run(*sign, "--options", "runtime", "--identifier", code_id, helper)
            verify_signature(helper, code_id, leaf, architectures)
        entitlements = () if assist else ("--entitlements", ROOT / "scripts/macos-release-entitlements.plist")
        run(*sign, "--options", "runtime", *entitlements, app)
        verify_signature(app, identifier, leaf, architectures, bundle=True)

        def zip_app(path):
            run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, path)

        submission = stage / "submission.zip"
        zip_app(submission)
        submit_and_staple(submission, app, credentials)
        run("syspolicy_check", "distribution", app)
        archive = stage / f"{filename}.zip"
        zip_app(archive)
        run("unzip", "-tq", archive)
        assets = [archive]
        if not assist:
            (volume / "Applications").symlink_to("/Applications")
            dmg = stage / f"{filename}.dmg"
            run("hdiutil", "create", "-volname", "QuietDesk", "-srcfolder", volume, "-format", "UDZO", dmg)
            dmg_id = f"{identifier}.dmg"
            run(*sign, "--identifier", dmg_id, dmg)
            verify_signature(dmg, dmg_id, leaf, ())
            submit_and_staple(dmg, dmg, credentials)
            run("hdiutil", "verify", dmg)
            run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
            assets.append(dmg)

        checksums = stage / f"SHA256SUMS-{filename}.txt"
        with checksums.open("w", encoding="utf-8") as destination:
            for asset in assets:
                digest = hashlib.sha256(asset.read_bytes()).hexdigest()
                destination.write(f"{digest}  {asset.name}\n")
        for asset in [*assets, checksums]:
            asset.replace(output / asset.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, nargs="+")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    try:
        parse_version(args.version)
        build = build_number(args.build)
        leaf = os.environ["QUIETDESK_SIGNING_LEAF_SHA1"]
        if not re.fullmatch(r"[0-9A-Fa-f]{40}", leaf):
            raise ValueError("Expected a pinned Developer ID certificate fingerprint")
        issuer = os.environ["QUIETDESK_NOTARY_ISSUER"]
        key_id = os.environ["QUIETDESK_NOTARY_KEY_ID"]
        encoded_key = os.environ["QUIETDESK_NOTARY_KEY_BASE64"]
        if not issuer or not key_id or not encoded_key:
            raise ValueError("Missing notary credentials")
        with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP")) as temporary:
            key = Path(temporary) / "notary.p8"
            key.write_bytes(base64.b64decode(encoded_key, validate=True))
            credentials = ("--key", key, "--key-id", key_id, "--issuer", issuer)
            args.output.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(prefix=".developer-id-", dir=args.output) as staging:
                staged = Path(staging)
                for app in args.app:
                    package(app, staged, args.version, build, args.revision, leaf, credentials)
                for asset in staged.iterdir():
                    asset.replace(args.output / asset.name)
    except subprocess.CalledProcessError as error:
        parser.exit(1, f"macOS release tool {error.cmd[0]} failed with exit code {error.returncode}\n")
    except (KeyError, OSError, ValueError) as error:
        parser.exit(1, f"Notarized macOS packaging failed: {error}\n")


if __name__ == "__main__":
    main()
