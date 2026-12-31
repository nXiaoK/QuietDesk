"""Copy the signed stable relay archives into GHCR without rebuilding them."""
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

from candidate import digest
from version import VERSION_PATTERN, parse_version

REPO = "nXiaoK/QuietDesk"
IMAGE = "ghcr.io/nxiaok/quietdesk-relay"
ARCHES = ("amd64", "arm64")
FEED = "QuietDesk-relay-update.json"
POINTER = "QuietDesk-relay-version.txt"


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def stable(ref):
    data = json.loads(run("gh", "api", f"repos/{REPO}/releases/{ref}"))
    tag = data["tag_name"]
    if (data["draft"] is not False or data["prerelease"] is not False
            or not tag.startswith("v") or not VERSION_PATTERN.fullmatch(tag[1:])):
        raise ValueError("Expected a public stable release")
    return tag


def download(folder, tag, name):
    run("gh", "release", "download", tag, "--repo", REPO, "--dir", folder, "--pattern", name)
    return folder / name


def verified_images(folder, latest):
    # A client-only release carries the signed feed from an earlier relay tag.
    feed = download(folder, latest, FEED)
    version = run("go", "-C", "relay", "run", "-mod=readonly", "../scripts/relay-release/main.go",
                  "verify", feed)
    tag = "v" + version
    if (parse_version(version) > parse_version(latest[1:])
            or download(folder, latest, POINTER).read_bytes() != (version + "\n").encode()
            or stable("tags/" + tag) != tag):
        raise ValueError("Stable release and signed relay version disagree")
    payload = json.loads(base64.b64decode(json.loads(feed.read_bytes())["payload"], validate=True))
    archives = {}
    for arch in ARCHES:
        path = download(folder, tag, f"quietdesk-relay-image-linux-{arch}.tar.gz")
        if payload["images"][arch] != {"size": path.stat().st_size, "sha256": digest(path)[7:]}:
            raise ValueError(f"Relay image does not match its signed manifest: {arch}")
        archives[arch] = path
    return version, archives


def publish(folder):
    latest = stable("latest")
    version, archives = verified_images(folder, latest)
    refs = []
    for arch, archive in archives.items():
        with tarfile.open(archive, "r:gz") as tar:
            entry, = json.load(tar.extractfile("manifest.json"))
            local, = entry["RepoTags"]
        if not re.fullmatch(r"(?:docker\.io/library/)?quietdesk-relay-(?:local|bootstrap):[a-zA-Z0-9.-]+", local):
            raise ValueError("Unexpected offline image tag")
        run("docker", "load", "--quiet", "--input", archive)
        if run("docker", "image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", local) != "linux/" + arch:
            raise ValueError(f"Unexpected platform for {local}")
        target = f"{IMAGE}:{version}-{arch}"
        run("docker", "tag", local, target)
        pushed = run("docker", "push", target)
        hashes = re.findall(r"digest: (sha256:[0-9a-f]{64})\b", pushed)
        if len(hashes) != 1:
            raise ValueError(f"Cannot pin pushed image for {arch}")
        refs.append(IMAGE + "@" + hashes[0])

    tools = ("docker", "buildx", "imagetools")
    tagged = f"{IMAGE}:{version}"
    run(*tools, "create", "--tag", tagged, *refs)
    index = json.loads(run(*tools, "inspect", "--raw", tagged))
    actual = [(item["platform"]["os"], item["platform"]["architecture"], IMAGE + "@" + item["digest"])
              for item in index["manifests"]]
    if sorted(actual) != sorted(("linux", arch, ref) for arch, ref in zip(ARCHES, refs)):
        raise ValueError("Incomplete or changed relay image index")
    if stable("latest") != latest:
        raise ValueError("Stable release changed during publication")
    run(*tools, "create", "--tag", IMAGE + ":main", "--tag", IMAGE + ":latest", *refs)
    print(f"Published {tagged} for linux/amd64 and linux/arm64 from {latest}")


if __name__ == "__main__":
    if os.environ.get("GITHUB_REPOSITORY") != REPO:
        raise SystemExit("Expected the official repository")
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as directory:
        publish(Path(directory))
