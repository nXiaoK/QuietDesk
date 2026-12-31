import base64
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import publish_relay_image as image


class PublishTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.calls = []
        self.sha = "f" * 40
        self.releases = []
        self.revision = self.sha
        self.assets = {}
        self.latest = ["v0.8.8", "v0.8.8"]
        self.arches = ["amd64", "arm64"]
        self.index = []
        self.prerelease = False
        self.broken = False
        self.change_index = False
        self.version = "0.8.7"
        for n, arch in enumerate(self.arches):
            tag = ["quietdesk-relay-local:0123456", "quietdesk-relay-bootstrap:0.8.7-arm64"][n]
            data = json.dumps([{"RepoTags": [tag]}]).encode()
            file = self.folder / f"quietdesk-relay-image-linux-{arch}.tar.gz"
            with tarfile.open(file, "w:gz") as archive:
                info = tarfile.TarInfo("manifest.json")
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
            self.assets[arch] = dict(size=file.stat().st_size, sha256=image.digest(file)[7:])
            self.index.append(dict(platform=dict(os="linux", architecture=arch), digest="sha256:" + str(n)*64))

    def run_tool(self, *cmd):
        self.calls.append(cmd)
        if cmd == ("git", "rev-parse", "HEAD"):
            return self.sha
        if cmd[:3] == ("gh", "run", "download"):
            return ""
        if cmd[:2] == ("gh", "api"):
            if cmd[2].endswith("/commits/main"):
                return self.sha
            if cmd[2].endswith("/releases?per_page=1"):
                return json.dumps(self.releases)
            tag = self.latest.pop(0) if cmd[2].endswith("/latest") else "v0.8.7"
            return json.dumps(dict(tag_name=tag, draft=False, prerelease=self.prerelease))
        if cmd[:3] == ("gh", "release", "download"):
            tag, name = cmd[3], cmd[-1]
            if name == image.FEED:
                payload = json.dumps(dict(images=self.assets)).encode()
                (self.folder / name).write_text(json.dumps(dict(payload=base64.b64encode(payload).decode())))
            elif name == image.POINTER:
                (self.folder / name).write_text(self.version + "\n")
            else:
                self.assertEqual(tag, "v0.8.7")
            return ""
        if cmd[0] == "go" and cmd[-2] == "verify":
            if self.broken:
                raise ValueError("invalid signature")
            return "0.8.7"
        if cmd[:3] == ("docker", "image", "inspect"):
            if cmd[4] == "{{json .Config.Labels}}":
                return json.dumps({"org.opencontainers.image.version": self.version,
                                   "org.opencontainers.image.revision": self.revision})
            return "linux/" + self.arches.pop(0)
        if cmd[:2] == ("docker", "push"):
            item = self.index[int(cmd[-1].endswith("arm64"))]
            return "result: digest: " + item["digest"] + " size: 891"
        if cmd[1] in ("load", "tag"):
            return ""
        if cmd[1:4] == ("buildx", "imagetools", "inspect"):
            return json.dumps(dict(manifests=self.index[:1] if self.change_index else self.index))
        if cmd[1:4] == ("buildx", "imagetools", "create"):
            return ""
        self.fail(cmd)

    def publish(self):
        with patch.object(image, "run", self.run_tool):
            image.publish(self.folder)

    def assert_no_latest(self):
        self.assertFalse(any(image.IMAGE + ":latest" in cmd for cmd in self.calls))

    def test_desktop_only_release_uses_signed_relay_archives(self):
        self.publish()
        self.assertEqual(self.calls[-1][4:], ("--tag", image.IMAGE + ":main", "--tag", image.IMAGE + ":latest",
                         *(image.IMAGE + "@" + x["digest"] for x in self.index)))

    def test_invalid_inputs_stop_before_docker(self):
        for field, value in [("broken", True), ("prerelease", True), ("version", "0.8.8"),
                             ("assets", {**self.assets, "arm64": {}})]:
            with self.subTest(field=field), patch.object(self, field, value):
                self.latest = ["v0.8.8"]
                with self.assertRaises(ValueError):
                    self.publish()
                self.assertFalse(any(cmd[0] == "docker" for cmd in self.calls))

    def test_wrong_architecture(self):
        self.arches.reverse()
        with self.assertRaises(ValueError):
            self.publish()
        self.assert_no_latest()

    def test_missing_platform(self):
        self.change_index = True
        with self.assertRaises(ValueError):
            self.publish()
        self.assert_no_latest()

    def test_changed_latest(self):
        self.latest[1] = "v0.8.9"
        with self.assertRaises(ValueError):
            self.publish()
        self.assert_no_latest()

    def bootstrap(self, **changes):
        env = dict(GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_SHA=self.sha, GITHUB_REF="refs/heads/main",
                   GITHUB_ACTOR="nXiaoK", GITHUB_TRIGGERING_ACTOR="nXiaoK", GITHUB_RUN_ID="1234")
        sums = "".join(f"{asset['sha256']}  quietdesk-relay-image-linux-{arch}.tar.gz\n"
                       for arch, asset in self.assets.items())
        (self.folder / "SHA256SUMS-images.txt").write_text(sums)
        with patch.dict(image.os.environ, {**env, **changes}), patch.object(image, "run", self.run_tool):
            image.publish(self.folder, "0.8.7")

    def test_initial_sync_uses_current_run_and_only_promotes_latest(self):
        self.bootstrap()
        self.assertTrue(any(call[:4] == ("gh", "run", "download", "1234") for call in self.calls))
        self.assertEqual(self.calls[-1][4:], ("--tag", image.IMAGE + ":latest",
                         *(image.IMAGE + "@" + x["digest"] for x in self.index)))

    def test_no_initial_sync_for_other_users_events_revisions_or_existing_releases(self):
        for field, value in dict(GITHUB_SHA="a"*40, GITHUB_ACTOR="other", GITHUB_REF="refs/heads/test",
                                 GITHUB_TRIGGERING_ACTOR="other", GITHUB_EVENT_NAME="release").items():
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.bootstrap(**{field: value})
        self.releases = [dict(tag_name="v0.8.5")]
        with self.assertRaises(ValueError):
            self.bootstrap()
        self.assertFalse(any(call[0] == "docker" for call in self.calls))

    def test_wrong_initial_archive_or_revision_never_promoted(self):
        self.revision = "3"*40
        with self.assertRaises(ValueError):
            self.bootstrap()
        self.assets["arm64"]["sha256"] = "0"*64
        with self.assertRaises(ValueError):
            self.bootstrap()
        self.assert_no_latest()
