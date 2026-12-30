"""Reconcile reviewed GitHub assets without rebuilding or replacing any of them."""
import json
import os
from pathlib import Path
import re
import subprocess

from candidate import INDEX, TARGETS, baseline, digest, match_release
from version import ROOT, VERSION_PATTERN, annotation, git, parse_version


def validate(record, releases, tag, revision, tag_message, expected, draft):
    if not re.fullmatch("sha256:[a-f0-9]{64}", expected):
        raise ValueError("The review digest must come from the candidate run")
    if (record["schema"] != 1 or record["tag"] != tag or record["revision"] != revision
            or f"Build-Number: {record['build']}" not in tag_message.splitlines()
            or not record["targets"] or not set(record["targets"]) <= TARGETS
            or (not record["previous"] and set(record["targets"]) != TARGETS)):
        raise ValueError("Unexpected candidate identity")
    selected = [r for r in releases if r["tag_name"] == tag]
    if len(selected) != 1:
        raise ValueError("No unique candidate")
    match_release(selected[0], record, expected, draft)
    previous = baseline(releases)
    if previous != record["previous"] or (previous and parse_version(tag[1:]) <= parse_version(previous[1:])):
        raise ValueError("Stale candidate, build against the current stable release")
    return selected[0]["id"]


def main():
    tag = os.environ["RELEASE_TAG"]
    expected = os.environ["REVIEW_DIGEST"]
    repo = os.environ["GITHUB_REPOSITORY"]
    if not tag.startswith("v") or not VERSION_PATTERN.fullmatch(tag[1:]) or repo != "nXiaoK/QuietDesk":
        raise ValueError("Invalid repository or tag")
    revision = git(ROOT, "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}")
    git(ROOT, "merge-base", "--is-ancestor", revision, "HEAD")
    path = Path(os.environ["RUNNER_TEMP"]) / INDEX
    subprocess.run(["gh", "release", "download", tag, "--repo", repo, "--pattern", INDEX, "--output", path], check=True)
    if digest(path) != expected:
        raise ValueError("Reviewed inventory digest mismatch")
    record = json.loads(path.read_text())
    pages = json.loads(subprocess.check_output(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"]))
    releases = [r for page in pages for r in page]
    release_id = validate(record, releases, tag, revision, annotation(ROOT, tag), expected, True)
    subprocess.run(["gh", "api", "--silent", "-X", "PATCH", f"repos/{repo}/releases/{release_id}",
                    "-F", "draft=false", "-F", "prerelease=true", "-f", "make_latest=false"], check=True)


if __name__ == "__main__":
    main()
