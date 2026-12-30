#!/usr/bin/env python3
"""Offline readiness check. No network, publishing credentials or mutations."""
import argparse
import json
from pathlib import Path
import re
import runpy
import time

from candidate import INDEX, TARGETS, baseline, digest, match_release
from version import ROOT, parse_version

release = runpy.run_path(str(ROOT / "scripts/release-changes.py"))


def rollout_version(version):
    parts = parse_version(version)
    if max(parts) > 2_147_483_647:
        raise ValueError("Policy version component out of range")
    return parts


def validate_full_rollout(policy, platform, target_version, build, manifest_digest, now):
    required = {"schema", "sequence", "platform", "channel", "issuedAt", "expiresAt",
                "percent", "blocked", "paused", "candidate"}
    target_fields = {"version", "build", "manifestSHA256"}
    if not isinstance(policy, dict) or set(policy) - {"fallback"} != required:
        raise ValueError("Invalid policy")
    for field in ("schema", "sequence", "issuedAt", "expiresAt", "percent"):
        if type(policy.get(field)) is not int:
            raise ValueError(f"Invalid policy field: {field}")
    blocked = policy.get("blocked")
    candidate = policy.get("candidate")
    if (policy["schema"] != 1 or policy.get("platform") != platform or policy.get("channel") != "stable"
            or not 0 < policy["sequence"] < 2 ** 53 or not 0 <= policy["issuedAt"] <= now < policy["expiresAt"]
            or policy["expiresAt"] - policy["issuedAt"] > 31 * 86400
            or policy["percent"] != 100 or policy.get("paused") is not False
            or not isinstance(blocked, list) or len(blocked) > 64 or target_version in blocked
            or not isinstance(candidate, dict) or set(candidate) != target_fields or candidate["version"] != target_version
            or type(candidate.get("build")) is not int or candidate["build"] != build
            or not 1 <= build <= 2_147_483_647 or not re.fullmatch("sha256:[0-9a-f]{64}", manifest_digest)
            or candidate.get("manifestSHA256") != manifest_digest[7:]):
        raise ValueError(f"{platform} has no active 100% stable authorization for these assets")
    for version in [*blocked, target_version]:
        rollout_version(version)
    other = policy.get("fallback")
    if "fallback" in policy and (not isinstance(other, dict) or set(other) != target_fields
            or rollout_version(other["version"]) >= rollout_version(target_version)
            or type(other.get("build")) is not int or not 0 < other["build"] < build
            or not isinstance(other["manifestSHA256"], str)
            or not re.fullmatch("[0-9a-f]{64}", other["manifestSHA256"])):
        raise ValueError("Invalid fallback")


def review(directory, policies, history, expected, stage, config, now):
    index = directory / INDEX
    if digest(index) != expected:
        raise ValueError("Inventory differs from the reviewed digest")
    record = json.loads(index.read_bytes())
    if (record["schema"] != 1 or not re.fullmatch("[a-f0-9]{40}", record["revision"])
            or not record["targets"] or not set(record["targets"]) <= TARGETS
            or len(set(record["targets"])) != len(record["targets"])):
        raise ValueError("Invalid candidate inventory")
    tag = record["tag"]
    release["version_of_tag"](tag)
    releases = json.loads(history.read_bytes())
    selected = [r for r in releases if r["tag_name"] == tag]
    if len(selected) != 1:
        raise ValueError("Expected one public prerelease in the offline snapshot")
    match_release(selected[0], record, expected, False)
    previous = baseline(releases)
    if previous != record["previous"] or previous and parse_version(previous[1:]) >= parse_version(tag[1:]):
        raise ValueError("The candidate no longer follows the stable baseline")
    if previous:
        if stage != "stable":
            raise ValueError("Transition is only valid for the first stable release")
    elif stage != "transition" or set(record["targets"]) != TARGETS:
        raise ValueError("First complete release must be reviewed as the compatibility transition")
    paths = list(directory.iterdir())
    if any(f.is_symlink() or not f.is_file() for f in paths):
        raise ValueError("Not a flat candidate directory")
    if {p.name: digest(p) for p in paths if p != index} != record["assets"]:
        raise ValueError("Local attachments changed after candidate review")

    stable = release["stable_inventory"](history)
    assets = {item["name"]: item for item in selected[0]["assets"]}
    receipt = {"stage": stage, "tag": tag, "reviewed": expected, "platforms": {}}
    for platform, name in release["CLIENT_MANIFEST_NAMES"].items():
        policy_path = policies / (platform + ".json")
        _, policy = release["verify_signature"]("policy", policy_path, config)
        inventory = stable
        if platform in record["targets"]:
            inventory = {**stable, tag: assets}
        info = release["inspect_manifest"](platform, directory / name, "nXiaoK/QuietDesk", inventory, config)
        if platform in record["targets"]:
            if info["tag"] != tag or info["build"] != record["build"]:
                raise ValueError("Candidate version or build differs")
        elif stable[info["tag"]][name]["digest"] != record["assets"][name]:
            raise ValueError("Carried manifest differs from the stable original")
        validate_full_rollout(policy, platform, info["version"], info["build"], record["assets"][name], now)
        receipt["platforms"][platform] = {**info, "sequence": policy["sequence"], "expiresAt": policy["expiresAt"],
                                           "policyDigest": digest(policy_path)}
    return receipt


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", choices=("transition", "stable"), required=True)
    parser.add_argument("--assets", required=True, type=Path)
    parser.add_argument("--policies", required=True, type=Path)
    parser.add_argument("--releases-json", required=True, type=Path)
    parser.add_argument("--digest", required=True)
    args = parser.parse_args()
    data = review(args.assets, args.policies, args.releases_json, args.digest, args.stage,
                  ROOT / "Resources/update-feed.json", int(time.time()))
    print(json.dumps({"offlineOnly": True, **data}, indent=2))
