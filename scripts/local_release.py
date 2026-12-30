#!/usr/bin/env python3
"""Build a reviewed local release and transfer only the sealed files to GitHub Releases."""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile

import candidate
import local_manifests as feeds
import local_package as packages
import promote
from candidate import INDEX, TARGETS, digest
from local_manifests import REPO
from version import ROOT, VERSION_PATTERN, annotation, build_number, git, parse_version

REPOSITORY_ID = 1517643881
API = f"repos/{REPO}"
REMOTE = f"https://github.com/{REPO}.git"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_contents(directory, names):
    require(directory.is_dir() and not directory.is_symlink(), f"Invalid package directory: {directory}")
    paths = list(directory.iterdir())
    require(all(path.is_file() and not path.is_symlink() and path.stat().st_size for path in paths),
            f"Unexpected or empty file in {directory}")
    require({p.name for p in paths} == names, f"Missing or unapproved attachments in {directory}")


def collect(meta, stage):
    require(meta["mode"] == "candidate", "Preview packages cannot be released")
    for part, (table, files) in packages.files_for(meta).items():
        folder = packages.destination(meta) / part
        check_contents(folder, {packages.RECEIPT, table, *files})
        receipt = json.loads((folder / packages.RECEIPT).read_bytes())
        require(receipt == packages.checked(meta, part, folder), f"Wrong source, build or checksum for {part}")
        for name, expected in receipt["files"].items():
            target = stage / name
            shutil.copyfile(folder / name, target)
            require(digest(target) == expected, f"Package changed during copy: {name}")
    images = stage / "SHA256SUMS-images.txt"
    with (stage / "SHA256SUMS.txt").open("ab") as sums:
        sums.write(images.read_bytes())
    images.unlink()


def asset_names(meta):
    names = {name for table, paths in packages.files_for(meta).values() for name in (table, *paths)}
    names.remove("SHA256SUMS-images.txt")
    return names | set(feeds.MANIFESTS.values()) | {feeds.RELAY, feeds.RELAY_VERSION}


def audit(meta, paths):
    env = packages.build_environment(meta, "audit")
    cmd = [sys.executable, "scripts/check-public-archive.py"]
    packages.run(cmd, env)
    packages.run([*cmd, "--version", meta["version"], "--build", str(meta["build"]), "--assets", *paths], env)


def inventory(meta, directory, previous):
    return candidate.inventory(sorted(p for p in directory.iterdir() if p.name != INDEX), dict(
        BUILT_TARGETS=",".join(sorted(TARGETS)), GITHUB_SHA=meta["revision"], RELEASE_BUILD=meta["build"],
        RELEASE_TAG="v" + meta["version"], PREVIOUS_TAG=previous))


def seal(meta, previous, key):
    require(meta["mode"] == "candidate", "Cannot seal previews")
    if previous:
        require(previous.startswith("v") and parse_version(previous[1:]) < parse_version(meta["version"]),
                "Invalid previous stable tag")
    target = packages.destination(meta) / "release"
    require(not target.exists() and not target.is_symlink(), "Refusing to replace a sealed candidate")
    packages.WORK.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=packages.WORK) as tmp:
        stage = Path(tmp) / "release"
        stage.mkdir()
        collect(meta, stage)
        audit(meta, sorted(stage.iterdir()))
        feeds.sign(stage, meta, key)
        check_contents(stage, asset_names(meta))
        feeds.check_feeds(stage, meta)
        record = inventory(meta, stage, previous)
        (stage / INDEX).write_text(json.dumps(record, sort_keys=True, indent=2) + "\n")
        require(packages.metadata(True) == meta, "Revision or tag history changed while signing")
        stage.rename(target)
    return target, digest(target / INDEX)


def checked_release(directory, tag, expected):
    require(tag.startswith("v") and VERSION_PATTERN.fullmatch(tag[1:]), "Invalid release tag")
    require(re.fullmatch("sha256:[a-f0-9]{64}", expected), "Explicit reviewed inventory digest required")
    index = directory / INDEX
    require(not directory.is_symlink() and not index.is_symlink() and index.is_file() and digest(index) == expected,
            "Reviewed inventory differs from local inventory")
    record = json.loads(index.read_bytes())
    meta = dict(version=tag[1:], build=build_number(record["build"]),
                revision=git(ROOT, "rev-parse", "HEAD"), mode="candidate")
    require(not git(ROOT, "status", "--porcelain"), "Use a clean checkout of the reviewed commit")
    check_contents(directory, asset_names(meta) | {INDEX})
    require(inventory(meta, directory, record["previous"]) == record, "Incomplete, stale or modified release")
    audit(meta, sorted(directory.iterdir()))
    feeds.check_feeds(directory, meta)
    return record


def gh(*args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("QUIETDESK_") and k != "SIGNING_IDENTITY"}
    env.update(GH_HOST="github.com", GH_PROMPT_DISABLED="1")
    return subprocess.check_output(["gh", *args], cwd=ROOT, env=env, text=True)


def history():
    pages = json.loads(gh("api", "--paginate", "--slurp", f"{API}/releases?per_page=100"))
    if pages == [[]]:
        return []
    return candidate.parse_history(pages)


def verify_origin(record):
    repo = json.loads(gh("api", API))
    require(repo["id"] == REPOSITORY_ID and repo["full_name"] == REPO and repo["private"] is False
            and repo["default_branch"] == "main", "Wrong release repository")
    require(json.loads(gh("api", "user"))["id"] == repo["owner"]["id"], "Repository owner required")
    require(git(ROOT, "branch", "--show-current") == "main" and
            git(ROOT, "remote", "get-url", "--push", "--all", "origin") == REMOTE and
            git(ROOT, "remote", "get-url", "--all", "origin") == REMOTE, "Unexpected branch or Git remote")
    branch = json.loads(gh("api", f"{API}/branches/main"))
    require(branch["protected"] is True and branch["commit"]["sha"] == record["revision"]
            == git(ROOT, "rev-parse", "HEAD"), "Remote protected main and package source must match")


def release_tags(lines):
    refs = {}
    for line in lines.splitlines():
        sha, ref = line.split()
        tag = ref.removeprefix("refs/tags/")
        if tag.startswith("v") and VERSION_PATTERN.fullmatch(tag[1:]):
            refs[tag] = sha
    return refs


def reserve(record, expected, create):
    tag = record["tag"]
    require(not git(ROOT, "status", "--porcelain") and git(ROOT, "rev-parse", "--is-shallow-repository") == "false",
            "Complete, clean checkout required")
    remote = release_tags(git(ROOT, "ls-remote", "--refs", "--tags", "origin"))
    local = release_tags(git(ROOT, "for-each-ref", "--format=%(objectname) %(refname)", "refs/tags/"))
    require({k: v for k, v in local.items() if k != tag} == {k: v for k, v in remote.items() if k != tag},
            "Synchronize all release tags before proceeding")
    require(all(parse_version(other[1:]) <= parse_version(tag[1:]) for other in remote), "A newer tag exists")
    message = f"QuietDesk {tag}\n\nBuild-Number: {record['build']}\nLocal-Inventory: {expected}"
    ref = "refs/tags/" + tag
    if tag not in local:
        require(create and tag not in remote, "Fetch the reserved tag first")
        plan = packages.metadata(True)
        require((plan["version"], plan["build"], plan["revision"]) ==
                (tag[1:], record["build"], record["revision"]), "Stale local version plan")
        git(ROOT, "tag", "-a", tag, record["revision"], "-m", message)
    require(annotation(ROOT, tag) == message and git(ROOT, "rev-parse", ref + "^{commit}") == record["revision"],
            "Tag belongs to a different candidate")
    if tag not in remote:
        require(create, "No reserved remote tag")
        git(ROOT, "push", "--no-follow-tags", "origin", f"{ref}:{ref}")
        remote = release_tags(git(ROOT, "ls-remote", "--refs", "--tags", "origin", ref))
    require(remote.get(tag) == git(ROOT, "rev-parse", ref), "Remote annotated tag does not match")
    return message


def upload(directory, record, expected, draft):
    require(draft["draft"] is True and draft["prerelease"] is True and draft["tag_name"] == record["tag"],
            "Only prerelease drafts can receive attachments")
    wanted = {**record["assets"], INDEX: expected}
    uploaded = {item["name"]: item["digest"] for item in draft["assets"]}
    require(len(uploaded) == len(draft["assets"]) and uploaded.items() <= wanted.items(),
            "Refusing to replace or delete previously uploaded files")
    pending = [directory / name for name in wanted if name not in uploaded]
    if pending:
        require(all(not p.is_symlink() and p.is_file() and digest(p) == wanted[p.name] for p in pending),
                "File changed before upload")
        gh("release", "upload", record["tag"], "--repo", REPO, *pending)
    fresh = json.loads(gh("api", f"{API}/releases/{draft['id']}"))
    candidate.match_release(fresh, record, expected, True)


def transfer(action, directory, tag, expected, policies=None):
    require(action in ("draft", "publish", "stable"), "Unknown remote action")
    record = checked_release(directory, tag, expected)
    verify_origin(record)
    releases = history()
    require(candidate.baseline(releases) == record["previous"], "The stable baseline changed")
    matches = [item for item in releases if item["tag_name"] == tag]
    require(len(matches) <= 1, "Ambiguous release")
    if action == "draft":
        require(not matches or matches[0]["draft"], "This release is already public")
        reserve(record, expected, not matches)
        if not matches:
            gh("release", "create", tag, "--repo", REPO, "--draft", "--prerelease", "--verify-tag",
               "--title", "QuietDesk " + tag[1:], "--notes-file", "docs/upgrade-notice.md")
        drafts = [item for item in history() if item["tag_name"] == tag]
        require(len(drafts) == 1, "Expected a single draft")
        upload(directory, record, expected, drafts[0])
        return
    message = reserve(record, expected, False)
    release_id = promote.validate(record, releases, tag, record["revision"], message, expected, action == "publish")
    stable = action == "stable"
    if stable:
        require(policies is not None and policies.is_dir(), "Stable rollout policies required")
        review = runpy.run_path(str(ROOT / "scripts/check-rollout.py"))["review"]
        packages.WORK.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=packages.WORK) as tmp:
            snapshot = Path(tmp) / "releases.json"
            snapshot.write_text(json.dumps(releases))
            review(directory, policies, snapshot, expected, "stable" if record["previous"] else "transition",
                   feeds.CONFIG, int(time.time()))
    verify_origin(record)
    require(promote.validate(record, history(), tag, record["revision"], message, expected,
                             not stable) == release_id, "Release ID changed")
    gh("api", "--silent", "-X", "PATCH", f"{API}/releases/{release_id}",
       "-F", "draft=false", "-F", "prerelease=" + str(not stable).lower(),
       "-f", "make_latest=" + str(stable).lower())
    current = json.loads(gh("api", f"{API}/releases/{release_id}"))
    require(current["prerelease"] is (not stable), "Unexpected published release status")
    candidate.match_release(current, record, expected, False, prerelease=not stable)
    if stable:
        require(json.loads(gh("api", f"{API}/releases/latest"))["id"] == release_id,
                "Release promoted but latest could not be confirmed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("plan", help="Print local candidate metadata without reserving a tag")
    seal_args = commands.add_parser("seal", help="Sign and audit complete packages locally")
    seal_args.add_argument("--previous", default="", help="Latest stable vX.Y.Z, omit only for the first release")
    for command in ("verify", "draft", "publish", "stable"):
        p = commands.add_parser(command, help={"verify": "Check locally, no GitHub calls",
            "draft": "Create a tag and upload a draft", "publish": "Make the reviewed draft a public prerelease",
            "stable": "Promote the verified prerelease to latest"}[command])
        p.add_argument("directory", type=Path)
        p.add_argument("--tag", required=True)
        p.add_argument("--digest", required=True)
        if command == "stable":
            p.add_argument("--policies", required=True, type=Path)
            p.add_argument("--confirm-latest", action="store_true", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    key = os.environ.pop(feeds.KEY, None)
    for name in ("QUIETDESK_ANDROID_KEYSTORE_PASS", "QUIETDESK_ANDROID_KEYSTORE", "SIGNING_IDENTITY"):
        os.environ.pop(name, None)
    if args.action in ("plan", "seal", "verify"):
        for name in ("GH_TOKEN", "GITHUB_TOKEN"):
            os.environ.pop(name, None)
    try:
        if args.action == "plan":
            meta = packages.metadata(True)
            print(json.dumps(meta, indent=2))
            print(packages.destination(meta))
        elif args.action == "seal":
            path, result = seal(packages.metadata(True), args.previous, key)
            print(path, result, sep="\n")
        elif args.action == "verify":
            checked_release(args.directory.absolute(), args.tag, args.digest)
            print("Verified", args.tag)
        else:
            if os.environ.get("GITHUB_ACTIONS"):
                raise ValueError("Run release operations locally")
            transfer(args.action, args.directory.absolute(), args.tag, args.digest, getattr(args, "policies", None))
            print(args.tag, args.action, "verified")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Local release stopped: {error}\n")


if __name__ == "__main__":
    main()
