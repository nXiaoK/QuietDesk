#!/usr/bin/env python3
"""Detect modified release targets, validate carried-forward manifests, and render release notes."""

from __future__ import annotations

import argparse
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from version import ROOT, VERSION_PATTERN, git, parse_version

TARGETS = ("macos", "windows", "ios", "android", "linux", "relay")
ALL_TARGETS = frozenset(TARGETS)
# All clients have signed manifests. Linux retains manual DEB / APT installation.
CLIENT_TARGETS = ("macos", "windows", "ios", "android", "linux")
CLIENT_SET = frozenset(CLIENT_TARGETS)
LINUX_SET = frozenset(("linux",))
APPLE_SET = frozenset(("macos", "ios"))
WINDOWS_ANDROID_SET = frozenset(("windows", "android"))
RUST_CORE_SET = WINDOWS_ANDROID_SET | LINUX_SET
MOBILE_SET = frozenset(("ios", "android"))

TARGET_LABELS = {
    "macos": "macOS",
    "windows": "Windows",
    "ios": "iOS",
    "android": "Android",
    "linux": "Linux",
    "relay": "Relay",
}

CLIENT_MANIFEST_NAMES = {
    "macos": "QuietDesk-update.json",
    "windows": "QuietDesk-windows-update.json",
    "ios": "QuietDesk-ios-update.json",
    "android": "QuietDesk-android-update.json",
    "linux": "QuietDesk-linux-update.json",
}

CLIENT_IDENTITIES = {
    "macos": ("bundleIdentifier", "local.quietdesk.app"),
    "ios": ("bundleIdentifier", "local.quietdesk.mobile"),
    "windows": ("appId", "QuietDesk.Windows"),
    "android": ("packageName", "local.quietdesk.mobile"),
}

# Installation packages mark the last actual build of each target. Every
# stable release also carries manifests, even when the packages did not change.
ASSET_PATTERNS = {
    "macos": r"QuietDesk-@-macOS-universal\.dmg",
    "windows": r"QuietDesk-@-Windows-(?:x64|arm64)\.zip",
    "ios": r"QuietDesk-@-iOS-unsigned\.ipa",
    "android": r"QuietDesk-@-Android-(?:arm64-v8a|universal)\.apk",
    "linux": r"quietdesk-client_@-[1-9][0-9]*_(?:amd64|arm64)\.deb",
    "relay": r"QuietDesk-Relay-@-linux-(?:amd64|arm64)\.tar\.gz",
}

SCOPE_START = "<!-- quietdesk-release-scope:start -->"
SCOPE_END = "<!-- quietdesk-release-scope:end -->"
SHA256_HEX_PATTERN = re.compile(r"^[0-9a-f]{64}$")
MAX_ENVELOPE_BYTES = 64 * 1024

ALL_TARGET_EXACT_FILES = frozenset({
    "version.json",
    "LICENSE",
    "AUTHORS.md",
    "scripts/version.py",
})

CLIENT_SHARED_FILES = frozenset({
    "protocol/registry.json",
    "scripts/check-wire-registry.py",
    "Resources/update-feed.json",
})

RUST_WORKSPACE_EXACT_FILES = frozenset({
    "windows/Cargo.toml",
    "windows/Cargo.lock",
    "windows/rust-toolchain.toml",
})

MACOS_EXACT_FILES = frozenset({
    "scripts/build-mac-assist.sh",
    "build-app.sh",
    "scripts/package-app.py",
    "scripts/prepare-macos-delta.py",
    "scripts/package-notarized-macos.py",
    "scripts/macos-release-entitlements.plist",
    "scripts/configure-update-feed.py",
    "scripts/import-ci-cert.sh",
    "scripts/cleanup-ci-cert.sh",
    "scripts/sign.sh",
    "scripts/check-cert-pin.sh",
    "scripts/run-all-checks.sh",
})

WINDOWS_EXACT_FILES = frozenset({
    "windows/rustfmt.toml",
    "windows/wine-check.Dockerfile",
    "scripts/build-windows.sh",
    "scripts/build-windows-assist.sh",
    "scripts/windows-toolchain.sh",
    # Diffs against releases before the two-target builder can include its deletion.
    "scripts/windows-openssl-arm64.sh",
    "scripts/windows-openssl.sh",
    "scripts/package-windows-installer.py",
    "scripts/run-windows-interop-checks.sh",
})

IOS_EXACT_FILES = frozenset({
    "scripts/build-ios.sh",
})

ANDROID_EXACT_FILES = frozenset({
    "scripts/build-android.sh",
    "scripts/android-toolchain.sh",
})

RELAY_ONLY_EXACT_FILES = frozenset({
    "scripts/build-relay.sh",
    "scripts/package-relay.py",
    "scripts/publish_relay_image.py",
    "scripts/relay-release/main.go",
    "scripts/check-relay-docker.py",
    ".github/workflows/relay-docker.yml",
    ".github/workflows/relay-image.yml",
})

IGNORED_EXACT_FILES = frozenset({
    "README.md",
    "README.en.md",
    "AGENTS.md",
    "BUILD-AND-CHECKS.md",
    ".gitignore",
    ".github/workflows/ci.yml",
    ".github/workflows/checks.yml",
    ".github/workflows/promote.yml",
    "scripts/check-public-archive.py",
    "scripts/candidate.py",
    "scripts/promote.py",
    "scripts/check-rollout.py",
    ".github/workflows/release.yml",
    ".github/workflows/select-macos-runners.yml",
    "scripts/local_package.py",
    "scripts/local_release.py",
    "scripts/local_manifests.py",
    "scripts/release-changes.py",
    "scripts/select-macos-runners.py",
    "scripts/check-update-tool.py",
    "scripts/check-relay-peer-interop.py",
    "scripts/check-android-localization.py",
    "scripts/analyze-performance.py",
    "scripts/locate-windows-panic.py",
    "scripts/run-media-path-lab.sh",
    "scripts/check-cargo-lock-age.py",
    "scripts/export-ci-cert.sh",
    "scripts/setup-cert.sh",
    "scripts/trust-cert.sh",
})

IGNORED_PREFIXES = (
    "windows/labs/rwp75/",
    "examples/",
    "protocol/fixtures/",
    "docs/",
    ".devin/",
    "generated_images/",
    "Preview/",
    "Checks/",
    "AppChecks/",
    "scripts/tests/",
)


def normalize_path(path: str) -> str:
    value = path.replace("\\", "/").strip()
    while value.startswith("./"):
        value = value[2:]
    return value


def classify_path(path: str) -> tuple[frozenset[str], str]:
    """Map a repo-relative file path to the affected release targets."""
    normalized = normalize_path(path)
    if not normalized:
        return frozenset(), "empty path"

    if normalized.startswith("linux/") or normalized == "scripts/build-linux-client.sh":
        return LINUX_SET, "Linux client source/build"

    if normalized.startswith("protocol/") and normalized.endswith(".md"):
        return frozenset(), "protocol documentation"

    # Shared across all targets
    if normalized in ALL_TARGET_EXACT_FILES:
        return ALL_TARGETS, "shared release metadata/license"
    if normalized == "scripts/ci-signing.sh":
        # Keep the existing full preflight for changes to shared signing.
        return ALL_TARGETS, "shared CI signing preflight"

    # Shared across all clients
    if normalized.startswith("account/"):
        return CLIENT_SET | LINUX_SET, "shared account module"

    if normalized.startswith("desktop/native/"):
        return frozenset(("windows", "linux")), "shared native desktop controllers"
    if normalized.startswith("desktop/") or normalized in {"scripts/build-workspace-ui.sh", "Resources/DeskDeviceIllustration.jpg"}:
        return frozenset(("macos", "windows", "linux")), "shared Tauri workspace"
    if normalized == "ios/QuietDeskMobile/Assets.xcassets/QuietDeskBrand.imageset/QuietDeskBrand.png":
        return frozenset(("macos", "windows", "ios", "linux")), "shared workspace brand"
    if normalized in RUST_WORKSPACE_EXACT_FILES:
        return RUST_CORE_SET | {"macos"}, "desktop and mobile Rust workspace"

    # Shared across all clients; the Linux DEB carries the account bridge and its licenses
    if normalized.startswith("account-helper/") or normalized == "Resources/AccountHelper-Licenses.txt":
        return CLIENT_SET | LINUX_SET, "shared client component"

    # Shared across updating clients
    if normalized in {"protocol/registry.json", "scripts/check-wire-registry.py"}:
        return CLIENT_SET - LINUX_SET, "wire registry consumers"
    if normalized.startswith("Sources/QuietDeskUpdateTool/") or normalized in CLIENT_SHARED_FILES:
        return CLIENT_SET, "shared updating client component"

    # Shared across Apple (macOS + iOS)
    if normalized.startswith("Sources/QuietDeskCore/") or normalized == "Package.swift":
        return APPLE_SET, "shared Apple core"

    # Shared across Windows + Android + Linux (Rust workspace & third-party licenses)
    if (
        normalized.startswith("windows/core/")
        or normalized.startswith("windows/licenses/")
    ):
        return RUST_CORE_SET, "shared Rust core"

    if normalized == "scripts/windows-cmake.sh":
        return WINDOWS_ANDROID_SET, "shared Windows/Android build script"

    # Shared across Mobile (iOS + Android)
    if normalized == "scripts/build-account-helper-mobile.sh":
        return MOBILE_SET, "shared mobile account helper build script"

    # Platform-specific: macOS
    if (
        normalized.startswith("Sources/QuietDesk/")
        or normalized.startswith("Sources/QuietDeskAssist/")
        or normalized.startswith("Sources/QuietDeskAssistSDK/")
        or normalized.startswith("Resources/")
        or normalized in MACOS_EXACT_FILES
    ):
        return frozenset(("macos",)), "macOS source/resources"

    # Platform-specific: Windows
    if (
        normalized.startswith("windows/app/")
        or normalized.startswith("windows/assist-sdk/")
        or normalized.startswith("windows/installer/")
        or normalized.startswith("windows/probe/")
        or normalized in WINDOWS_EXACT_FILES
    ):
        return frozenset(("windows",)), "Windows source/installer"

    # Platform-specific: iOS
    if normalized.startswith("ios/") or normalized in IOS_EXACT_FILES:
        return frozenset(("ios",)), "iOS source/build"

    # Platform-specific: Android
    if normalized.startswith("android/") or normalized in ANDROID_EXACT_FILES:
        return frozenset(("android",)), "Android source/build"

    if normalized.startswith("relay/") or normalized in RELAY_ONLY_EXACT_FILES:
        return frozenset(("relay",)), "Relay binary/deploy"

    # Explicitly ignored non-release files (docs, tests, local check runners, workflow itself)
    if normalized in IGNORED_EXACT_FILES or normalized.startswith(IGNORED_PREFIXES):
        return frozenset(), "non-release file"
    if normalized.startswith("scripts/run-") and normalized.endswith(("-checks.sh", "-checks.py")):
        return frozenset(), "non-release check script"

    # Conservative fallback: unknown root/shared paths trigger all targets
    return ALL_TARGETS, "unclassified path (conservative full build)"


def parse_targets_argument(value: str) -> tuple[str, list[str]]:
    raw = (value or "auto").strip().lower()
    if raw in ("auto", "all"):
        return raw, []
    selected: list[str] = []
    for part in raw.split(","):
        item = part.strip()
        if not item:
            continue
        if item not in ALL_TARGETS:
            raise ValueError(f"Unsupported target: {item!r}. Expected auto, all, or {', '.join(TARGETS)}")
        if item not in selected:
            selected.append(item)
    if not selected:
        raise ValueError("Target list cannot be empty")
    return "manual", selected


def version_of_tag(tag: str):
    if not isinstance(tag, str) or not tag.startswith("v"):
        raise ValueError("Expected vX.Y.Z tag")
    return parse_version(tag[1:])


def stable_inventory(path: Path) -> dict:
    """Read the flat, fully paginated GitHub Releases REST response."""
    releases = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(releases, list):
        raise ValueError("Expected a list of releases")
    result = {}
    for release in releases:
        if not isinstance(release, dict):
            raise ValueError("Expected a release object")
        if release.get("draft") is not False or release.get("prerelease") is not False:
            continue
        tag = release.get("tag_name")
        if not isinstance(tag, str) or not tag.startswith("v") or not VERSION_PATTERN.fullmatch(tag[1:]):
            continue
        if tag in result or not isinstance(release.get("assets"), list):
            raise ValueError(f"Duplicate release or missing assets for {tag}")
        result[tag] = {}
        for item in release["assets"]:
            if not isinstance(item, dict) or not isinstance(item.get("name"), str):
                raise ValueError(f"Invalid asset for {tag}")
            if item.get("state", "uploaded") != "uploaded":
                continue
            if item["name"] in result[tag]:
                raise ValueError(f"Duplicate asset for {tag}")
            result[tag][item["name"]] = item
    return result


def last_package_tag(inventory: dict, target: str) -> str:
    for tag in sorted(inventory, key=version_of_tag, reverse=True):
        pattern = ASSET_PATTERNS[target].replace("@", re.escape(tag[1:]))
        if any(re.fullmatch(pattern, name) for name in inventory[tag]):
            return tag
    return ""


def check_baseline(inventory: dict, stable_tag: str, current_tag: str):
    if max(inventory, key=version_of_tag, default="") != stable_tag:
        raise ValueError("Stable tag must be the highest published non-prerelease tag (or empty for first build)")
    current = version_of_tag(current_tag)
    if stable_tag and version_of_tag(stable_tag) >= current:
        raise ValueError("The candidate must be newer than the stable release")


def detect_changes(root: Path, inventory: dict, stable_tag: str, current_tag: str,
                   targets_arg: str = "auto", ref: str = "HEAD", *, package_only: bool = False) -> dict:
    mode, manual_targets = parse_targets_argument(targets_arg)
    check_baseline(inventory, stable_tag, current_tag)
    merged = set(git(root, "tag", "--merged", ref, "--list", "v*").splitlines())
    if stable_tag and stable_tag not in merged:
        raise ValueError("The stable release must be an ancestor of this candidate")
    if not package_only and not stable_tag and mode == "manual" and set(manual_targets) != ALL_TARGETS:
        raise ValueError("The first release must build all targets")

    # A manual release might have skipped relevant changes. Diff each target
    # against its actual last package, never against a carried manifest or a
    # newer prerelease tag. Cache per baseline to avoid repeating git diff.
    baselines = {target: last_package_tag(inventory, target) for target in TARGETS}
    diffs: dict[str, list[str]] = {}
    triggers: dict[str, list[str]] = {}
    for target, tag in baselines.items():
        if mode == "all" or target in manual_targets:
            triggers[target] = ["manual selection"]
        elif mode == "manual":
            if not package_only and tag not in merged:
                raise ValueError(f"No stable package to carry forward for {target}")
            triggers[target] = []
        elif tag not in merged:
            triggers[target] = ["no stable package baseline"]
        else:
            if tag not in diffs:
                # Count both sides of a rename across platform directories.
                diff = git(root, "diff", "--name-only", "-z", "--no-renames", f"refs/tags/{tag}..{ref}", "--")
                diffs[tag] = [p for p in diff.split("\0") if p]
            triggers[target] = [p for p in diffs[tag] if target in classify_path(p)[0]]
    built = [target for target in TARGETS if triggers[target]]
    return {
        **{target: bool(triggers[target]) for target in TARGETS},
        "mode": "auto-initial" if mode == "auto" and not stable_tag else mode,
        "package_only": package_only,
        "any_release": bool(built),
        "any_client": bool(CLIENT_SET.intersection(built)),
        "built_targets": built,
        "previous_tag": stable_tag,
        "baselines": baselines,
        "triggers": triggers,
        "changed_files": sorted({p for paths in diffs.values() for p in paths}),
    }


def format_detect_summary(detection: dict, current_tag: str = "") -> str:
    lines = ["### Release target detection", ""]
    package_only = detection.get("package_only", False)
    if package_only:
        lines.append("Actions artifacts only. This run will not create a tag or release.")
        lines.append("")
    if current_tag:
        label = "Package version" if package_only else "Candidate tag"
        lines.append(f"- {label}: `{current_tag}`")
    lines.append(f"- Mode: `{detection['mode']}`")
    lines.append(f"- Baseline tag: `{detection['previous_tag'] or 'none'}`")
    lines.append(f"- Changed files since baseline: `{len(detection['changed_files'])}`")
    lines.append("")
    lines.append("| Target | Last stable package | Action | Sample trigger |")
    lines.append("| --- | --- | --- | --- |")
    for target in TARGETS:
        action = "Build" if detection[target] else ("Skip" if package_only else "Skip (carry forward)")
        triggers = detection["triggers"].get(target) or []
        if triggers:
            sample = ", ".join(f"`{item}`" for item in triggers[:3])
            if len(triggers) > 3:
                sample += f" (+{len(triggers) - 3} more)"
        else:
            sample = "-"
        lines.append(f"| {TARGET_LABELS[target]} | {detection['baselines'][target] or '-'} | {action} | {sample} |")
    if not detection["any_release"]:
        lines.append("")
        lines.append("> No release-affecting files changed since the last release tag; skipping build and release publication.")
    return "\n".join(lines) + "\n"


def openssl():
    if sys.platform == "darwin":
        for prefix in ("/opt/homebrew", "/usr/local"):
            binary = Path(prefix) / "opt/openssl@3/bin/openssl"
            if binary.is_file():
                return str(binary)
    return "openssl"


def verify_signature(platform: str, path: Path, config_path: Path):
    raw = path.read_bytes()
    if not 0 < len(raw) <= MAX_ENVELOPE_BYTES:
        raise ValueError("Manifest size out of range")
    envelope = json.loads(raw)
    if not isinstance(envelope, dict) or type(envelope.get("format")) is not int or envelope["format"] != 1:
        raise ValueError("Unexpected manifest format")
    if platform == "policy" and set(envelope) != {"format", "keyID", "payload", "signature"}:
        raise ValueError("Unexpected policy envelope fields")
    key_id = envelope.get("keyID")
    config = json.loads(config_path.read_text(encoding="utf-8"))
    keys = [item["key"] for item in config["publicKeys"] if item["id"] == key_id]
    if not isinstance(key_id, str) or not key_id or len(keys) != 1:
        raise ValueError("Unknown or ambiguous manifest keyID")
    key = base64.b64decode(keys[0], validate=True)
    signature = base64.b64decode(envelope["signature"], validate=True)
    payload = base64.b64decode(envelope["payload"], validate=True)
    if len(key) != 32 or len(signature) != 64:
        raise ValueError("Expected a 32-byte Ed25519 public key and a signature of 64 bytes")

    # Same domain separation and raw payload bytes as the native update tool.
    prefix = b"QuietDesk-rollout-policy-v1\n" if platform == "policy" else CLIENT_MANIFEST_NAMES[platform].replace(".json", "-v1\n").encode("ascii")
    with tempfile.TemporaryDirectory() as tmp:
        public, sig, message = (Path(tmp) / name for name in ("public", "sig", "message"))
        public.write_bytes(bytes.fromhex("302a300506032b6570032100") + key)  # RFC 8410 SubjectPublicKeyInfo
        sig.write_bytes(signature)
        message.write_bytes(prefix + payload)
        verified = subprocess.run(
            [openssl(), "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER",
             "-inkey", public, "-sigfile", sig, "-in", message],
            capture_output=True,
        )
    if verified.returncode:
        raise ValueError(f"{platform} manifest signature verification failed (requires OpenSSL 3+)")
    return key_id, json.loads(payload)


def inspect_manifest(platform: str, manifest_path: Path, repository: str, inventory: dict,
                     config_path: Path = ROOT / "Resources/update-feed.json") -> dict:
    """Require an authentically signed manifest pointing to real stable assets."""
    key_id, payload = verify_signature(platform, manifest_path, config_path)
    if not isinstance(payload, dict) or type(payload.get("schema")) is not int or payload["schema"] != 1:
        raise ValueError("Unexpected manifest schema")
    if platform != "linux":
        field, expected = CLIENT_IDENTITIES[platform]
        if payload.get(field) != expected:
            raise ValueError(f"Invalid {platform} manifest {field}")
    version = payload.get("version")
    parse_version(version)
    build = payload.get("build")
    if type(build) is not int or build <= 0:
        raise ValueError("Invalid manifest build")
    tag = "v" + version
    if tag != last_package_tag(inventory, platform):
        raise ValueError(f"{platform} manifest must refer to its last stable package")
    origin = f"https://github.com/{repository}/releases"
    if platform != "linux" and payload.get("releaseNotesURL") != f"{origin}/tag/{tag}":
        raise ValueError("Release notes URL does not match repository or tag")

    def check(entry, suffix):
        name = suffix if platform == "linux" else f"QuietDesk-{version}-{suffix}"
        asset = inventory[tag].get(name)
        if not isinstance(entry, dict) or entry.get("url") != f"{origin}/download/{tag}/{name}" or not asset:
            raise ValueError(f"Missing stable asset or inconsistent URL for {name}")
        size, digest = entry.get("size"), entry.get("sha256")
        if type(size) is not int or size <= 0 or asset.get("size") != size:
            raise ValueError(f"Inconsistent size for {name}")
        if not isinstance(digest, str) or not SHA256_HEX_PATTERN.fullmatch(digest):
            raise ValueError(f"Invalid SHA-256 for {name}")
        if asset.get("digest") is not None and asset["digest"] != "sha256:" + digest:
            raise ValueError(f"Inconsistent SHA-256 for {name}")

    if platform == "macos":
        check(payload.get("archive"), "macOS-universal.zip")
        if payload.get("delta") is not None:
            delta = payload["delta"]
            base, source_build = delta["fromVersion"], delta["fromBuild"]
            if (parse_version(base) >= parse_version(version) or "v" + base not in inventory
                    or type(source_build) is not int or not 0 < source_build < build):
                raise ValueError("Invalid macOS delta baseline")
            check(delta.get("archive"), f"macOS-universal-from-{base}-{source_build}.qdelta")
    elif platform == "linux":
        packages = payload["packages"]
        if not isinstance(packages, dict) or set(packages) != {"amd64", "arm64"}:
            raise ValueError("Invalid Linux package set")
        for arch, item in packages.items():
            check(item, f"quietdesk-client_{version}-{build}_{arch}.deb")
    elif platform == "ios":
        check(payload.get("ipa"), "iOS-unsigned.ipa")
    elif platform == "windows":
        packages = payload["packages"]
        if not isinstance(packages, dict) or set(packages) != {"x64", "arm64"}:
            raise ValueError("Invalid Windows package set")
        for arch, items in packages.items():
            check(items["portable"], f"Windows-{arch}.zip")
            if items.get("installer") is not None:
                check(items["installer"], f"Windows-{arch}-Setup.exe")
    elif platform == "android":
        packages = payload["packages"]
        if not isinstance(packages, dict) or set(packages) != {"arm64-v8a", "universal"}:
            raise ValueError("Invalid Android package set")
        for abi, item in packages.items():
            check(item, f"Android-{abi}.apk")

    return {"platform": platform, "version": version, "build": build, "tag": tag, "keyID": key_id}


def strip_existing_scope_block(notes: str) -> str:
    pattern = re.compile(
        re.escape(SCOPE_START) + r".*?" + re.escape(SCOPE_END) + r"\s*",
        re.DOTALL,
    )
    # A draft rerun starts with an existing generated body. The workflow
    # inserts the current notice once, both for signing and in public notes.
    clean = pattern.sub("", notes.replace("\r\n", "\n")).strip()
    notice = (ROOT / "docs/upgrade-notice.md").read_text(encoding="utf-8").strip()
    return clean.replace(notice, "").strip() if notice else clean


def render_release_notes(
    version: str,
    tag: str,
    repository: str,
    built_targets: list[str],
    manifest_dir: Path | None = None,
    previous_tag: str = "",
    releases_json_path: Path | None = None,
    existing_notes: str = "",
) -> str:
    built_set = {item.strip().lower() for item in built_targets if item.strip()}
    if built_set - ALL_TARGETS or tag != "v" + version:
        raise ValueError("Invalid release targets or tag")
    inventory = stable_inventory(releases_json_path) if releases_json_path is not None else {}
    check_baseline(inventory, previous_tag, tag)
    rows: list[str] = [
        SCOPE_START,
        "## 本次打包范围",
        "",
        "| 端 / 组件 | 本次状态 | 下载版本 |",
        "| --- | --- | --- |",
    ]
    has_unchanged = False
    for target in TARGETS:
        label = TARGET_LABELS[target]
        if target in built_set:
            rows.append(f"| {label} | 本次更新 | `{tag}`（见下方附件） |")
            continue

        has_unchanged = True
        origin_tag = last_package_tag(inventory, target)
        if not origin_tag:
            raise ValueError(f"No stable package for {target}")
        if target in CLIENT_SET and manifest_dir is not None:
            inspect_manifest(target, manifest_dir / CLIENT_MANIFEST_NAMES[target], repository, inventory)
        url = f"https://github.com/{repository}/releases/tag/{origin_tag}"
        rows.append(f"| {label} | 未改动（沿用） | [{origin_tag}]({url}) |")

    if has_unchanged:
        rows.append("")
        rows.append("> 未改动客户端已自动沿用对应版本的更新清单（`QuietDesk-*-update.json`），应用内检查更新不受影响。")
    rows.append(SCOPE_END)

    scope_block = "\n".join(rows)
    cleaned_notes = strip_existing_scope_block(existing_notes)
    if cleaned_notes:
        return f"{scope_block}\n\n{cleaned_notes}\n"
    return f"{scope_block}\n"


def _write_github_outputs(path: str, detection: dict) -> None:
    lines = [
        *(f"{target}={'true' if detection[target] else 'false'}" for target in TARGETS),
        f"any_release={'true' if detection['any_release'] else 'false'}",
        f"any_client={'true' if detection['any_client'] else 'false'}",
        f"previous_tag={detection['previous_tag']}",
        f"built_targets={','.join(detection['built_targets'])}",
    ]
    with open(path, "a", encoding="utf-8") as handle:
        for line in lines:
            handle.write(line + "\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    detect_cmd = subparsers.add_parser("detect", help="Detect release targets affected since the last release tag")
    detect_cmd.add_argument("--root", type=Path, default=ROOT)
    detect_cmd.add_argument("--targets", default="auto")
    detect_cmd.add_argument("--current-tag", required=True)
    detect_cmd.add_argument("--stable-tag", required=True, help="Highest stable release tag, empty for first build")
    detect_cmd.add_argument("--releases-json", type=Path, required=True)
    detect_cmd.add_argument("--ref", default="HEAD")
    detect_cmd.add_argument("--github-output", action="store_true")
    detect_cmd.add_argument("--package-only", action="store_true", help="Build artifacts without carrying manifests or reserving a tag")
    detect_cmd.add_argument("--summary-file", default="")

    package_cmd = subparsers.add_parser("stable-package", help="Find last stable package tag, empty if none")
    package_cmd.add_argument("--releases-json", type=Path, required=True)
    package_cmd.add_argument("--platform", choices=TARGETS, required=True)

    validate_cmd = subparsers.add_parser(
        "validate-carried-manifest",
        help="Validate a signed QuietDesk-*-update.json carried forward from a previous release",
    )
    validate_cmd.add_argument("--platform", choices=CLIENT_TARGETS, required=True)
    validate_cmd.add_argument("--manifest", type=Path, required=True)
    validate_cmd.add_argument("--config", type=Path, default=ROOT / "Resources/update-feed.json")
    validate_cmd.add_argument("--repository", required=True)
    validate_cmd.add_argument("--releases-json", type=Path, required=True)

    notes_cmd = subparsers.add_parser("render-notes", help="Render release notes with built/carried-forward table")
    notes_cmd.add_argument("--version", required=True)
    notes_cmd.add_argument("--tag", required=True)
    notes_cmd.add_argument("--repository", required=True)
    notes_cmd.add_argument("--built", default="")
    notes_cmd.add_argument("--manifest-dir", type=Path, default=None)
    notes_cmd.add_argument("--previous-tag", default="")
    notes_cmd.add_argument("--releases-json", type=Path, default=None)
    notes_cmd.add_argument("--notes-file", type=Path, default=None)
    notes_cmd.add_argument("--out", type=Path, required=True)

    subparsers.add_parser("strip-notes", help="Strip any previous generated scope block from stdin release notes")

    args = parser.parse_args(argv)
    try:
        if args.command == "detect":
            detection = detect_changes(args.root, stable_inventory(args.releases_json), args.stable_tag,
                                       args.current_tag, targets_arg=args.targets, ref=args.ref,
                                       package_only=args.package_only)
            if args.github_output:
                output_path = os.environ.get("GITHUB_OUTPUT")
                if not output_path:
                    raise ValueError("GITHUB_OUTPUT environment variable is not set")
                _write_github_outputs(output_path, detection)
            if args.summary_file:
                with open(args.summary_file, "a", encoding="utf-8") as handle:
                    handle.write(format_detect_summary(detection, current_tag=args.current_tag))
            print(json.dumps(detection, ensure_ascii=False))
            return 0

        if args.command == "stable-package":
            print(last_package_tag(stable_inventory(args.releases_json), args.platform))
            return 0

        if args.command == "validate-carried-manifest":
            info = inspect_manifest(
                platform=args.platform,
                manifest_path=args.manifest,
                repository=args.repository,
                config_path=args.config,
                inventory=stable_inventory(args.releases_json),
            )
            print(json.dumps(info, ensure_ascii=False))
            return 0

        if args.command == "render-notes":
            existing_notes = ""
            if args.notes_file is not None and args.notes_file.is_file():
                existing_notes = args.notes_file.read_text(encoding="utf-8")
            built = [item.strip() for item in args.built.split(",") if item.strip()]
            rendered = render_release_notes(
                version=args.version,
                tag=args.tag,
                repository=args.repository,
                built_targets=built,
                manifest_dir=args.manifest_dir,
                previous_tag=args.previous_tag,
                releases_json_path=args.releases_json,
                existing_notes=existing_notes,
            )
            args.out.write_text(rendered, encoding="utf-8")
            return 0

        if args.command == "strip-notes":
            cleaned = strip_existing_scope_block(sys.stdin.read())
            if cleaned:
                sys.stdout.write(cleaned + "\n")
            return 0
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"release-changes failed: {error}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
