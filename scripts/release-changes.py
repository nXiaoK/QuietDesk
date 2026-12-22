#!/usr/bin/env python3
"""Detect modified release targets, validate carried-forward manifests, and render release notes."""

from __future__ import annotations

import argparse
import base64
import fnmatch
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import unquote, urlparse

from version import ROOT, VERSION_PATTERN, git, parse_version

TARGETS = ("macos", "windows", "ios", "android", "linux", "server", "relay")
ALL_TARGETS = frozenset(TARGETS)
# Clients with a signed update manifest. The Linux DEB has none and is not built on macOS.
CLIENT_TARGETS = ("macos", "windows", "ios", "android")
CLIENT_SET = frozenset(CLIENT_TARGETS)
LINUX_SET = frozenset(("linux",))
APPLE_SET = frozenset(("macos", "ios"))
WINDOWS_ANDROID_SET = frozenset(("windows", "android"))
RUST_CORE_SET = WINDOWS_ANDROID_SET | LINUX_SET
MOBILE_SET = frozenset(("ios", "android"))
CLIENT_AND_SERVER_SET = frozenset(("macos", "windows", "ios", "android", "server"))
RELAY_AND_SERVER_SET = frozenset(("relay", "server"))

TARGET_LABELS = {
    "macos": "macOS",
    "windows": "Windows",
    "ios": "iOS",
    "android": "Android",
    "linux": "Linux",
    "server": "Account Server",
    "relay": "Relay",
}

CLIENT_MANIFEST_NAMES = {
    "macos": "QuietDesk-update.json",
    "windows": "QuietDesk-windows-update.json",
    "ios": "QuietDesk-ios-update.json",
    "android": "QuietDesk-android-update.json",
}

RELEASE_ASSET_PATTERNS = {
    "macos": "QuietDesk-*-macOS-*.dmg",
    "windows": "QuietDesk-*-Windows-*.zip",
    "ios": "QuietDesk-*-iOS-*.ipa",
    "android": "QuietDesk-*-Android-*.apk",
    "linux": "quietdesk-client_*.deb",
    "server": "QuietDesk-Server-*.tar.gz",
    "relay": "QuietDesk-Relay-*.tar.gz",
}

SCOPE_START = "<!-- quietdesk-release-scope:start -->"
SCOPE_END = "<!-- quietdesk-release-scope:end -->"
SHA256_HEX_PATTERN = re.compile(r"^[0-9a-f]{64}$")
MAX_ENVELOPE_BYTES = 64 * 1024

ALL_TARGET_EXACT_FILES = frozenset({
    "version.json",
    "LICENSE",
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

SERVER_EXACT_FILES = frozenset({
    "scripts/build-server.sh",
    "scripts/package-server.py",
    "scripts/check-server-docker.py",
    "scripts/run-account-go-checks.sh",
    "scripts/run-account-headscale-checks.sh",
    ".github/workflows/account-server.yml",
    ".github/workflows/server-image.yml",
})

RELAY_ONLY_EXACT_FILES = frozenset({
    "relay/Dockerfile",
    "relay/.dockerignore",
    "relay/compose.yaml",
    "relay/compose.image.yaml",
    "relay/deploy.sh",
    "relay/quietdesk-relay.sh",
    "relay/quietdesk-relay.service",
    "relay/README.md",
    "scripts/build-relay.sh",
    "scripts/package-relay.py",
    "scripts/relay-release/main.go",
    "scripts/check-relay-docker.py",
    ".github/workflows/relay-docker.yml",
    ".github/workflows/relay-image.yml",
})

IGNORED_EXACT_FILES = frozenset({
    "scripts/browser-host-checks.cjs",
    "scripts/browser-account-checks.cjs",
    "README.md",
    "README.en.md",
    "AGENTS.md",
    "BUILD-AND-CHECKS.md",
    ".gitignore",
    ".github/workflows/ci.yml",
    ".github/workflows/release.yml",
    ".github/workflows/select-macos-runners.yml",
    "scripts/release-changes.py",
    "scripts/select-macos-runners.py",
    "scripts/mobile-account-fixture.sh",
    "scripts/check-update-tool.py",
    "scripts/check-relay-peer-interop.py",
    "scripts/check-connection-reports.py",
    "scripts/check-windows-account-interop.py",
    "scripts/run-windows-account-failover-check.sh",
    "scripts/analyze-performance.py",
    "scripts/locate-windows-panic.py",
    "scripts/check-cargo-lock-age.py",
    "scripts/export-ci-cert.sh",
    "scripts/setup-cert.sh",
    "scripts/trust-cert.sh",
})

IGNORED_PREFIXES = (
    "prototypes/browser-control/",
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

    if normalized.startswith("account/cmd/quietdesk-managed-mac/"):
        return frozenset({"macos"}), "macOS managed heartbeat"

    # Shared across all clients + Account Server
    if normalized.startswith("account/"):
        return CLIENT_AND_SERVER_SET | LINUX_SET, "shared account module"

    # Bundled by the Mac app and compiled into both Rust desktop clients.
    if normalized == "Resources/DeskCoast.jpg":
        return frozenset(("macos", "windows", "linux")), "shared desktop illustration"

    # Shared across all clients; the Linux DEB carries the account bridge and its licenses
    if normalized.startswith("tailnet/") or normalized == "Resources/Tailnet-Licenses.txt":
        return CLIENT_SET | LINUX_SET, "shared client component"

    # Shared across the 4 clients with an update manifest
    if normalized.startswith("Sources/QuietDeskUpdateTool/") or normalized in CLIENT_SHARED_FILES:
        return CLIENT_SET, "shared updating client component"

    # Shared across Apple (macOS + iOS)
    if normalized.startswith("Sources/QuietDeskCore/") or normalized == "Package.swift":
        return APPLE_SET, "shared Apple core"

    # Shared across Windows + Android + Linux (Rust workspace & third-party licenses)
    if (
        normalized.startswith("windows/core/")
        or normalized.startswith("windows/licenses/")
        or normalized in RUST_WORKSPACE_EXACT_FILES
    ):
        return RUST_CORE_SET, "shared Rust core"

    if normalized == "scripts/windows-cmake.sh":
        return WINDOWS_ANDROID_SET, "shared Windows/Android build script"

    # Shared across Mobile (iOS + Android)
    if normalized == "scripts/build-tailnet-mobile.sh":
        return MOBILE_SET, "shared mobile tailnet build script"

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

    # Platform-specific: Server
    if normalized.startswith("server/") or normalized in SERVER_EXACT_FILES:
        return frozenset(("server",)), "Account server source/deploy"

    # Platform-specific: Relay-only deployment/CLI files
    if (
        normalized.startswith("relay/cmd/")
        or normalized.startswith("relay/docker/")
        or normalized in RELAY_ONLY_EXACT_FILES
    ):
        return frozenset(("relay",)), "Relay binary/deploy"

    # Remaining relay/ files (Go library, go.mod, ticket-vectors) are also imported by server/go.mod
    if normalized.startswith("relay/"):
        return RELAY_AND_SERVER_SET, "shared Relay library imported by server"

    # Explicitly ignored non-release files (docs, tests, local check runners, workflow itself)
    if normalized in IGNORED_EXACT_FILES or normalized.startswith(IGNORED_PREFIXES):
        return frozenset(), "non-release file"
    if normalized.startswith("scripts/run-") and normalized.endswith(("-checks.sh", "-checks.py")):
        return frozenset(), "non-release check script"

    # Conservative fallback: unknown root/shared paths trigger all targets
    return ALL_TARGETS, "unclassified path (conservative full build)"


def classify_paths(paths: list[str]) -> dict:
    enabled = {target: False for target in TARGETS}
    triggers: dict[str, list[str]] = {target: [] for target in TARGETS}
    ignored: list[str] = []

    for raw_path in paths:
        normalized = normalize_path(raw_path)
        if not normalized:
            continue
        targets, _ = classify_path(normalized)
        if not targets:
            ignored.append(normalized)
            continue
        for target in targets:
            enabled[target] = True
            triggers[target].append(normalized)

    built_targets = [target for target in TARGETS if enabled[target]]
    any_client = any(enabled[target] for target in CLIENT_TARGETS)
    any_release = bool(built_targets)
    return {
        **enabled,
        "any_release": any_release,
        "any_client": any_client,
        "built_targets": built_targets,
        "triggers": triggers,
        "ignored": ignored,
    }


def find_previous_tag(root: Path, current_tag: str = "", ref: str = "HEAD") -> str:
    """Return the highest semantic vX.Y.Z tag merged into ref prior to current_tag."""
    try:
        names = git(root, "tag", "--merged", ref, "--list", "v*").splitlines()
    except subprocess.CalledProcessError:
        return ""

    current_version = None
    if current_tag.startswith("v") and VERSION_PATTERN.fullmatch(current_tag[1:]):
        current_version = parse_version(current_tag[1:])

    candidates: list[str] = []
    for name in names:
        if not (name.startswith("v") and VERSION_PATTERN.fullmatch(name[1:])):
            continue
        if current_version is not None:
            if parse_version(name[1:]) >= current_version:
                continue
        elif current_tag and name == current_tag:
            continue
        candidates.append(name)

    if not candidates:
        return ""
    return max(candidates, key=lambda item: parse_version(item[1:]))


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


def detect_changes(root: Path, targets_arg: str = "auto", current_tag: str = "", ref: str = "HEAD") -> dict:
    mode, manual_targets = parse_targets_argument(targets_arg)
    previous_tag = find_previous_tag(root, current_tag=current_tag, ref=ref)
    changed_files: list[str] = []

    if mode == "all":
        result = {target: True for target in TARGETS}
        result.update({
            "any_release": True,
            "any_client": True,
            "built_targets": list(TARGETS),
            "triggers": {target: ["manual: all"] for target in TARGETS},
            "ignored": [],
            "mode": "all",
            "previous_tag": previous_tag,
            "changed_files": changed_files,
        })
        return result

    if mode == "manual":
        result = {target: (target in manual_targets) for target in TARGETS}
        result.update({
            "any_release": bool(manual_targets),
            "any_client": any(target in manual_targets for target in CLIENT_TARGETS),
            "built_targets": [target for target in TARGETS if target in manual_targets],
            "triggers": {target: (["manual selection"] if target in manual_targets else []) for target in TARGETS},
            "ignored": [],
            "mode": "manual",
            "previous_tag": previous_tag,
            "changed_files": changed_files,
        })
        return result

    # mode == "auto"
    if not previous_tag:
        result = {target: True for target in TARGETS}
        result.update({
            "any_release": True,
            "any_client": True,
            "built_targets": list(TARGETS),
            "triggers": {target: ["no previous release tag"] for target in TARGETS},
            "ignored": [],
            "mode": "auto-initial",
            "previous_tag": "",
            "changed_files": changed_files,
        })
        return result

    diff_output = git(root, "diff", "--name-only", f"{previous_tag}..{ref}")
    changed_files = [normalize_path(line) for line in diff_output.splitlines() if line.strip()]
    classified = classify_paths(changed_files)
    classified.update({
        "mode": "auto",
        "previous_tag": previous_tag,
        "changed_files": changed_files,
    })
    return classified


def format_detect_summary(detection: dict, current_tag: str = "") -> str:
    lines = ["### Release target detection", ""]
    if current_tag:
        lines.append(f"- Candidate tag: `{current_tag}`")
    lines.append(f"- Mode: `{detection['mode']}`")
    lines.append(f"- Baseline tag: `{detection['previous_tag'] or 'none (full build)'}`")
    lines.append(f"- Changed files since baseline: `{len(detection['changed_files'])}`")
    lines.append("")
    lines.append("| Target | Action | Sample trigger |")
    lines.append("| --- | --- | --- |")
    for target in TARGETS:
        action = "Build" if detection[target] else "Skip (carry forward)"
        triggers = detection["triggers"].get(target) or []
        if triggers:
            sample = ", ".join(f"`{item}`" for item in triggers[:3])
            if len(triggers) > 3:
                sample += f" (+{len(triggers) - 3} more)"
        else:
            sample = "-"
        lines.append(f"| {TARGET_LABELS[target]} | {action} | {sample} |")
    if not detection["any_release"]:
        lines.append("")
        lines.append("> No release-affecting files changed since the last release tag; skipping build and release publication.")
    return "\n".join(lines) + "\n"


def _extract_tag_from_archive_url(url_value: str, repository: str) -> str:
    if not isinstance(url_value, str) or not url_value:
        raise ValueError("Archive URL is missing")
    parsed = urlparse(url_value)
    if parsed.scheme != "https" or (parsed.hostname or "").lower() != "github.com":
        raise ValueError(f"Archive URL must point to https://github.com: {url_value}")
    if parsed.fragment or parsed.query:
        raise ValueError(f"Archive URL must not contain query or fragment: {url_value}")
    prefix = f"/{repository}/releases/download/"
    if not parsed.path.startswith(prefix):
        raise ValueError(f"Archive URL does not match repository {repository}: {url_value}")
    remainder = parsed.path[len(prefix):]
    parts = [part for part in remainder.split("/") if part]
    if len(parts) < 2:
        raise ValueError(f"Archive URL must include release tag and asset name: {url_value}")
    for part in parsed.path.split("/"):
        decoded = unquote(part)
        if decoded in (".", "..") or "/" in decoded or "\\" in decoded:
            raise ValueError(f"Archive URL contains unsafe path segment: {url_value}")
    tag = parts[0]
    if not (tag.startswith("v") and VERSION_PATTERN.fullmatch(tag[1:])):
        raise ValueError(f"Archive URL tag is not a valid semantic release tag: {tag}")
    return tag


def _validate_archive_entry(entry: object, field_name: str, repository: str) -> str:
    if not isinstance(entry, dict):
        raise ValueError(f"{field_name} must be an object")
    size = entry.get("size")
    if isinstance(size, bool) or not isinstance(size, int) or size <= 0:
        raise ValueError(f"{field_name}.size must be a positive integer")
    sha256_value = entry.get("sha256")
    if not isinstance(sha256_value, str) or not SHA256_HEX_PATTERN.fullmatch(sha256_value):
        raise ValueError(f"{field_name}.sha256 must be 64 lowercase hex characters")
    return _extract_tag_from_archive_url(entry.get("url", ""), repository)


def inspect_manifest(
    platform: str,
    manifest_path: Path,
    repository: str,
    config_path: Path | None = None,
) -> dict:
    """Validate a signed QuietDesk update envelope and return its metadata and origin release tag."""
    if platform not in CLIENT_SET:
        raise ValueError(f"Unsupported client platform: {platform}")
    raw_bytes = manifest_path.read_bytes()
    if len(raw_bytes) == 0 or len(raw_bytes) > MAX_ENVELOPE_BYTES:
        raise ValueError(f"Manifest size out of range: {len(raw_bytes)} bytes")

    envelope = json.loads(raw_bytes.decode("utf-8"))
    if not isinstance(envelope, dict):
        raise ValueError("Manifest envelope must be a JSON object")
    if envelope.get("format") != 1:
        raise ValueError(f"Unsupported manifest format: {envelope.get('format')!r}")

    key_id = envelope.get("keyID")
    if not isinstance(key_id, str) or not key_id.strip():
        raise ValueError("Manifest envelope missing keyID")

    if config_path is not None:
        feed_config = json.loads(config_path.read_text(encoding="utf-8"))
        public_keys = feed_config.get("publicKeys") or []
        if public_keys:
            allowed_ids = {item.get("id") for item in public_keys if isinstance(item, dict)}
            if key_id not in allowed_ids:
                raise ValueError(f"Manifest keyID {key_id!r} is not present in {config_path}")

    signature_b64 = envelope.get("signature")
    if not isinstance(signature_b64, str) or not signature_b64:
        raise ValueError("Manifest envelope missing signature")
    try:
        signature_bytes = base64.b64decode(signature_b64, validate=True)
    except Exception as exc:
        raise ValueError(f"Manifest signature is not valid base64: {exc}") from exc
    if len(signature_bytes) != 64:
        raise ValueError(f"Manifest Ed25519 signature must be 64 bytes, got {len(signature_bytes)}")

    payload_b64 = envelope.get("payload")
    if not isinstance(payload_b64, str) or not payload_b64:
        raise ValueError("Manifest envelope missing payload")
    try:
        payload_bytes = base64.b64decode(payload_b64, validate=True)
        payload = json.loads(payload_bytes.decode("utf-8"))
    except Exception as exc:
        raise ValueError(f"Manifest payload is not valid base64 JSON: {exc}") from exc
    if not isinstance(payload, dict):
        raise ValueError("Manifest payload must be a JSON object")
    if payload.get("schema") != 1:
        raise ValueError(f"Unsupported payload schema: {payload.get('schema')!r}")

    version = payload.get("version")
    parse_version(version)
    build = payload.get("build")
    if isinstance(build, bool) or not isinstance(build, int) or build <= 0:
        raise ValueError(f"Invalid manifest build number: {build!r}")

    notes_url = payload.get("releaseNotesURL")
    parsed_notes = urlparse(notes_url) if isinstance(notes_url, str) else None
    if parsed_notes is None or parsed_notes.scheme != "https" or (parsed_notes.hostname or "").lower() != "github.com":
        raise ValueError(f"Invalid releaseNotesURL: {notes_url!r}")

    archive_tags: list[str] = []
    if platform == "macos":
        archive_tags.append(_validate_archive_entry(payload.get("archive"), "archive", repository))
    elif platform == "ios":
        archive_tags.append(_validate_archive_entry(payload.get("ipa"), "ipa", repository))
    elif platform == "windows":
        packages = payload.get("packages")
        if not isinstance(packages, dict) or not packages:
            raise ValueError("Windows manifest missing packages map")
        for arch, entry in packages.items():
            if not isinstance(entry, dict):
                raise ValueError(f"Windows packages.{arch} must be an object")
            archive_tags.append(_validate_archive_entry(entry.get("portable"), f"packages.{arch}.portable", repository))
            if entry.get("installer") is not None:
                archive_tags.append(_validate_archive_entry(entry.get("installer"), f"packages.{arch}.installer", repository))
    elif platform == "android":
        packages = payload.get("packages")
        if not isinstance(packages, dict) or not packages:
            raise ValueError("Android manifest missing packages map")
        for abi, entry in packages.items():
            archive_tags.append(_validate_archive_entry(entry, f"packages.{abi}", repository))

    unique_tags = set(archive_tags)
    if len(unique_tags) != 1:
        raise ValueError(f"Manifest archive URLs reference inconsistent release tags: {sorted(unique_tags)}")

    return {
        "platform": platform,
        "version": version,
        "build": build,
        "tag": archive_tags[0],
        "keyID": key_id,
    }


def _find_release_tag_for_asset(releases: list[dict], pattern: str, exclude_tag: str = "") -> str:
    matched: list[tuple[tuple[int, int, int], str]] = []
    for release in releases:
        if not isinstance(release, dict) or release.get("draft"):
            continue
        tag = release.get("tag_name")
        if not isinstance(tag, str) or tag == exclude_tag:
            continue
        if not (tag.startswith("v") and VERSION_PATTERN.fullmatch(tag[1:])):
            continue
        assets = release.get("assets") or []
        if any(isinstance(asset, dict) and fnmatch.fnmatch(str(asset.get("name", "")), pattern) for asset in assets):
            matched.append((parse_version(tag[1:]), tag))
    if not matched:
        return ""
    matched.sort(key=lambda item: item[0], reverse=True)
    return matched[0][1]


def strip_existing_scope_block(notes: str) -> str:
    pattern = re.compile(
        re.escape(SCOPE_START) + r".*?" + re.escape(SCOPE_END) + r"\s*",
        re.DOTALL,
    )
    return pattern.sub("", notes).strip()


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
    releases_data: list[dict] = []
    if releases_json_path is not None and releases_json_path.is_file():
        loaded = json.loads(releases_json_path.read_text(encoding="utf-8"))
        if isinstance(loaded, list):
            releases_data = loaded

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
        origin_tag = ""
        if target in CLIENT_SET and manifest_dir is not None:
            manifest_file = manifest_dir / CLIENT_MANIFEST_NAMES[target]
            if manifest_file.is_file():
                try:
                    info = inspect_manifest(target, manifest_file, repository)
                    origin_tag = info["tag"]
                except Exception:
                    origin_tag = ""
        if not origin_tag and releases_data:
            origin_tag = _find_release_tag_for_asset(releases_data, RELEASE_ASSET_PATTERNS[target], exclude_tag=tag)
        if not origin_tag and target == "linux" and releases_data:
            rows.append(f"| {label} | 未改动 | 尚无发布包 |")
            continue
        if not origin_tag:
            origin_tag = previous_tag

        if origin_tag:
            url = f"https://github.com/{repository}/releases/tag/{origin_tag}"
            rows.append(f"| {label} | 未改动（沿用） | [{origin_tag}]({url}) |")
        else:
            rows.append(f"| {label} | 未改动（沿用） | 沿用上一版本 |")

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
    detect_cmd.add_argument("--current-tag", default="")
    detect_cmd.add_argument("--ref", default="HEAD")
    detect_cmd.add_argument("--github-output", action="store_true")
    detect_cmd.add_argument("--summary-file", default="")

    validate_cmd = subparsers.add_parser(
        "validate-carried-manifest",
        help="Validate a signed QuietDesk-*-update.json carried forward from a previous release",
    )
    validate_cmd.add_argument("--platform", choices=CLIENT_TARGETS, required=True)
    validate_cmd.add_argument("--manifest", type=Path, required=True)
    validate_cmd.add_argument("--config", type=Path, default=ROOT / "Resources/update-feed.json")
    validate_cmd.add_argument("--repository", required=True)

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
            detection = detect_changes(args.root, targets_arg=args.targets, current_tag=args.current_tag, ref=args.ref)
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

        if args.command == "validate-carried-manifest":
            info = inspect_manifest(
                platform=args.platform,
                manifest_path=args.manifest,
                repository=args.repository,
                config_path=args.config if args.config.is_file() else None,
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
    except (ValueError, KeyError, OSError, json.JSONDecodeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"release-changes failed: {error}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
