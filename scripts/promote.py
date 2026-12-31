"""Reconcile reviewed GitHub assets without rebuilding or replacing any of them."""
from http.client import HTTPException, HTTPSConnection
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import time

from candidate import INDEX, TARGETS, baseline, digest, match_release, release_history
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


def fetch_policy(platform, limit):
    # The same public HTTPS endpoint as the clients. Do not follow redirects or send GitHub credentials.
    connection = HTTPSConnection("desk.xiaok.eu.org", timeout=15)
    try:
        connection.request("GET", f"/api/v1/updates/stable/{platform}.json")
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError(f"Missing {platform} stable rollout policy (HTTP {response.status})")
        body = response.read(limit + 1)
        if not 0 < len(body) <= limit:
            raise ValueError(f"Invalid {platform} stable rollout policy size")
        return body
    except (HTTPException, OSError) as error:
        raise ValueError(f"Cannot retrieve the {platform} stable rollout policy") from error
    finally:
        connection.close()


def review_stable(repo, record, releases, expected, assets):
    # Reuse the offline gate, including its checks of carried manifests and package bytes.
    gate = runpy.run_path(str(ROOT / "scripts/check-rollout.py"))
    subprocess.run(["gh", "release", "download", record["tag"], "--repo", repo,
                    "--dir", assets, "--skip-existing"], check=True)
    history = assets.parent / "history.json"
    history.write_text(json.dumps(releases))
    policies = assets.parent / "policies"
    policies.mkdir()
    for platform in gate["release"]["CLIENT_TARGETS"]:
        policy = fetch_policy(platform, gate["release"]["MAX_ENVELOPE_BYTES"])
        (policies / f"{platform}.json").write_bytes(policy)
    stage = "stable" if record["previous"] else "transition"
    receipt = gate["review"](assets, policies, history, expected, stage,
                             ROOT / "Resources/update-feed.json", int(time.time()))
    return min(item["expiresAt"] for item in receipt["platforms"].values())


def publish(assets):
    tag = os.environ["RELEASE_TAG"]
    expected = os.environ["REVIEW_DIGEST"]
    repo = os.environ["GITHUB_REPOSITORY"]
    if not tag.startswith("v") or not VERSION_PATTERN.fullmatch(tag[1:]) or repo != "nXiaoK/QuietDesk":
        raise ValueError("Invalid repository or tag")
    stage = os.environ["RELEASE_STAGE"]
    stable = stage == "stable"
    if stage not in ("prerelease", "stable") or os.environ["CONFIRM_LATEST"] != str(stable).lower():
        raise ValueError("Select stable and confirm_latest together to promote an existing prerelease")
    if stable and os.environ["STABLE_AUTHORIZED"] != "true":
        raise ValueError("Stable promotion requires the repository owner on protected main")
    ref = f"refs/tags/{tag}"
    revision = git(ROOT, "rev-parse", "--verify", f"{ref}^{{commit}}")
    git(ROOT, "merge-base", "--is-ancestor", revision, "HEAD")
    path = assets / INDEX
    subprocess.run(["gh", "release", "download", tag, "--repo", repo, "--pattern", INDEX, "--output", path], check=True)
    if digest(path) != expected:
        raise ValueError("Reviewed inventory digest mismatch")
    record = json.loads(path.read_text())
    releases = release_history(repo)
    message = annotation(ROOT, tag)
    release_id = validate(record, releases, tag, revision, message, expected, not stable)
    if stable:
        expires = review_stable(repo, record, releases, expected, assets)
        if validate(record, release_history(repo), tag, revision, message, expected, False) != release_id:
            raise ValueError("The reviewed release ID changed during rollout verification")
    api = f"repos/{repo}"
    remote_tag = subprocess.check_output(
        ["gh", "api", f"{api}/git/ref/tags/{tag}", "--jq", ".object.sha"], text=True).strip()
    if remote_tag != git(ROOT, "rev-parse", "--verify", ref):
        raise ValueError("The reviewed tag changed")
    if stable and int(time.time()) >= expires:
        raise ValueError("Stable rollout authorization expired during verification")
    endpoint = f"{api}/releases/{release_id}"
    subprocess.run(["gh", "api", "--silent", "-X", "PATCH", endpoint,
                    "-F", "draft=false", "-F", "prerelease=" + str(not stable).lower(),
                    "-f", "make_latest=" + str(stable).lower()], check=True)
    published = json.loads(subprocess.check_output(["gh", "api", endpoint]))
    match_release(published, record, expected, False, prerelease=not stable)
    if stable and json.loads(subprocess.check_output(["gh", "api", f"{api}/releases/latest"]))["id"] != release_id:
        raise ValueError("Published the stable release but could not confirm Latest")
    print(f"Verified {tag} as {stage} at {revision}")


def main():
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as tmp:
        assets = Path(tmp) / "assets"
        assets.mkdir()
        publish(assets)


if __name__ == "__main__":
    main()
