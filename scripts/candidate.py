"""Build a reviewable inventory. Never advance a release or mutable image tag here."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from version import VERSION_PATTERN, parse_version, PUBLISHED_BUILD, PUBLISHED_VERSION

INDEX = "QuietDesk-candidate.json"
TARGETS = {"macos", "windows", "android", "ios", "linux", "relay"}


def baseline(releases):
    if not isinstance(releases, list):
        raise ValueError("Missing release history")
    versions = [r["tag_name"][1:] for r in releases
                if r["draft"] is False and r["prerelease"] is False
                and r["tag_name"].startswith("v") and VERSION_PATTERN.fullmatch(r["tag_name"][1:])]
    return "v" + max(versions, key=parse_version) if versions else ""


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            h.update(block)
    return "sha256:" + h.hexdigest()


def inventory(paths, env):
    targets = env["BUILT_TARGETS"].split(",")
    tag, previous = env["RELEASE_TAG"], env["PREVIOUS_TAG"]
    build = int(env["RELEASE_BUILD"])
    if (not tag.startswith("v") or parse_version(tag[1:]) <= parse_version(PUBLISHED_VERSION)
            or build <= PUBLISHED_BUILD or not re.fullmatch("[0-9a-f]{40}", env["GITHUB_SHA"])
            or len(set(targets)) != len(targets) or not set(targets) <= TARGETS
            or (not previous and set(targets) != TARGETS)
            or (previous and (not previous.startswith("v") or parse_version(previous[1:]) >= parse_version(tag[1:])))):
        raise ValueError("Invalid release metadata or incomplete initial build")
    hashes = {}
    for p in paths:
        if p.name in hashes or p.name == INDEX or not p.is_file() or p.is_symlink() or not p.stat().st_size:
            raise ValueError("Duplicate or invalid asset")
        hashes[p.name] = digest(p)
    if not hashes:
        raise ValueError("Empty inventory")
    return {"schema": 1, "tag": tag, "build": build, "revision": env["GITHUB_SHA"],
            "previous": previous, "targets": targets, "assets": hashes}


def match_release(release, record, index_digest, draft, *, prerelease=True):
    if (release["tag_name"] != record["tag"] or release["draft"] is not draft
            or release["prerelease"] is not prerelease):
        raise ValueError("Unexpected release state")
    expected = {**record["assets"], INDEX: index_digest}
    actual = {item["name"]: item["digest"] for item in release["assets"]}
    if len(release["assets"]) != len(expected) or actual != expected:
        raise ValueError("Release inventory or digests differ from reviewed packages")


def release_history(repo):
    # The REST response includes the per-asset digest, even on gh versions
    # where the formatted release view omits it.
    pages = json.loads(subprocess.check_output(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"]))
    return parse_history(pages)


def parse_history(pages):
    # A candidate must already exist here. Do not accept missing or malformed pages.
    if not isinstance(pages, list) or not pages:
        raise ValueError("Missing release pages")
    releases = []
    for page in pages:
        if not isinstance(page, list) or not page:
            raise ValueError("Empty or malformed release page")
        for entry in page:
            if (not isinstance(entry, dict) or not isinstance(entry.get("tag_name"), str)
                    or type(entry.get("id")) is not int or entry["id"] < 1
                    or type(entry.get("draft")) is not bool or type(entry.get("prerelease")) is not bool
                    or not isinstance(entry.get("assets"), list)):
                raise ValueError("Malformed release metadata")
            releases.append(entry)
    return releases


def release_metadata(repo, tag):
    matches = [item for item in release_history(repo) if item["tag_name"] == tag]
    if len(matches) != 1:
        raise ValueError("Missing or ambiguous candidate release")
    return matches[0]


def seal(paths):
    data = inventory(paths, os.environ)
    path = Path(os.environ["RUNNER_TEMP"]) / INDEX
    path.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
    gh = ["gh", "release"]
    repo = ["--repo", os.environ["GITHUB_REPOSITORY"]]
    tag = data["tag"]
    draft = release_metadata(repo[1], tag)
    if not draft["draft"] or not draft["prerelease"]:
        raise ValueError("Only prerelease drafts accept candidate uploads")
    subprocess.run([*gh, "upload", tag, *repo, "--clobber", *paths, path], check=True)
    index_digest = digest(path)
    match_release(release_metadata(repo[1], tag), data, index_digest, True)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as log:
        print(f"Reviewed draft input for {tag} ({data['revision']})\n\n`{index_digest}`", file=log)


if __name__ == "__main__":
    if sys.argv[1] == "baseline":
        print("stable=" + baseline(json.loads(Path(sys.argv[2]).read_text())))
    elif sys.argv[1] == "seal":
        seal([Path(arg) for arg in sys.argv[2:]])
    else:
        raise SystemExit("Expected baseline or seal")
