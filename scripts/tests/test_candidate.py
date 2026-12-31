import json
import re
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import candidate
import promote


class CandidateTests(unittest.TestCase):
    def test_stable_history(self):
        self.assertEqual(candidate.baseline([]), "")
        releases = [{"tag_name": tag, "draft": draft, "prerelease": pre}
                    for tag, draft, pre in [("v0.8.10", False, False), ("v0.8.9", False, False),
                                            ("v0.9.2", False, True), ("v1.0.0", True, False),
                                            ("test", False, False)]]
        self.assertEqual(candidate.baseline(releases), "v0.8.10")
        with self.assertRaises(ValueError):
            candidate.baseline({})

    @patch("candidate.subprocess.check_output")
    def test_candidate_pages_must_contain_only_arrays_of_releases(self, query):
        draft = dict(id=1, tag_name="v0.8.6", draft=True, prerelease=True, assets=[])
        stable = dict(id=2, tag_name="v0.8.5", draft=False, prerelease=False, assets=[])

        def find(pages):
            query.return_value = json.dumps(pages).encode()
            return candidate.release_metadata("nXiaoK/QuietDesk", "v0.8.6")

        self.assertEqual(find([[stable], [draft]]), draft)
        for result in (None, {}, [], [[]], [draft], [[], [draft]], [[draft], {}], [[draft], [False]],
                       [[draft], [dict(stable, draft="false")]], [[draft], [draft]]):
            with self.subTest(result=result), self.assertRaises(ValueError):
                find(result)

    def test_draft_integrity(self):
        env = dict(GITHUB_SHA="c"*40, RELEASE_TAG="v0.8.6", PREVIOUS_TAG="v0.8.5",
                   RELEASE_BUILD="274", BUILT_TARGETS="macos,windows")
        with tempfile.TemporaryDirectory() as parent:
            file = Path(parent) / "release.zip"
            file.write_bytes(b"fixture")
            for change in [dict(RELEASE_BUILD="272"), dict(PREVIOUS_TAG=""), dict(PREVIOUS_TAG="v0.8.6"),
                           dict(BUILT_TARGETS="unrecognized"), dict(RELEASE_TAG="v0.8.6-rc")]:
                with self.assertRaises(ValueError):
                    candidate.inventory([file], {**env, **change})
            with self.assertRaises(ValueError):
                candidate.inventory([file, file], env)
            record = candidate.inventory([file], env)
            items = [{"name": file.name, "digest": candidate.digest(file)},
                     {"name": candidate.INDEX, "digest": "index"}]
            release = dict(tag_name=env["RELEASE_TAG"], draft=True, prerelease=True, assets=items)
            candidate.match_release(release, record, "index", True)
            for change in [dict(draft=False), dict(prerelease=False), dict(assets=items[:1]),
                           dict(assets=items+items), dict(tag_name="v0.8.5")]:
                with self.assertRaises(ValueError):
                    candidate.match_release({**release, **change}, record, "index", True)
            items[0]["digest"] = "changed"
            with self.assertRaises(ValueError):
                candidate.match_release(release, record, "index", True)

    def test_only_manual_entry_points_and_reusable_workflows(self):
        root = Path(__file__).resolve().parents[2] / ".github/workflows"
        files = [p for p in root.iterdir() if p.suffix in {".yml", ".yaml"}]
        self.assertTrue(files)
        for path in files:
            with self.subTest(path=path.name):
                source = path.read_text()
                header = re.findall(r"(?ms)^on:\n(.*?)(?=^\S)", source)
                self.assertEqual(len(header), 1)
                events = {line.strip() for line in header[0].splitlines()
                          if line.startswith("  ") and not line.startswith("   ") and line.strip()}
                self.assertTrue(events)
                self.assertLessEqual(events, {"workflow_call:", "workflow_dispatch:"})
                if path.name == "relay-image.yml":
                    self.assertEqual(events, {"workflow_dispatch:"})
                    self.assertNotIn("github.event.release", source)
                    # Only GitHub-owned actions are needed to publish the existing archives.
                    self.assertEqual(re.findall(r"(?m)^ +- uses: ([^@]+)@", source),
                                     ["actions/checkout", "actions/setup-go"])
                    for guard in ("github.event_name == 'workflow_dispatch'", "github.ref == 'refs/heads/main'",
                                  "github.repository == 'nXiaoK/QuietDesk'", "ref: main",
                                  "docker buildx version", "docker login ghcr.io", "--password-stdin",
                                  "scripts/publish_relay_image.py", "packages: write"):
                        self.assertIn(guard, source)
                for upload in source.split("uses: actions/upload-artifact@")[1:]:
                    self.assertRegex(upload, r"^[^\n]*\n +with:\n(?: +[^\n]+\n)*? +retention-days: 1\n")
                if path.name != "select-macos-runners.yml":
                    self.assertIn("workflow_dispatch:", events)
        ci = (root / "ci.yml").read_text()
        self.assertIn("!cancelled() && needs.windows-cross.result == 'success'", ci)

    def test_workflow_gates(self):
        workflows = ROOT / ".github/workflows"
        release = (workflows / "release.yml").read_text()
        for item in ("workflow_dispatch:", "fetch-depth: 0", "--draft --prerelease", "--stable-tag",
                     "scripts/check-public-archive.py", "scripts/candidate.py seal", "validate-carried-manifest",
                     "prepare-macos-delta.py", "verify-windows", "verify-ios", "verify-android", "check-key",
                     "QUIETDESK_REQUIRE_CERT: '1'", "QUIETDESK_REQUIRE_SELF_SIGNED: '1'",
                     'test -n "$QUIETDESK_SIGNING_LEAF_SHA1"',
                     'test -n "$QUIETDESK_ANDROID_SIGNING_CERT_SHA256"', "--platform relay"):
            self.assertIn(item, release)
        self.assertEqual(release.count("set -o pipefail\n          gh api --paginate"), 2)
        self.assertEqual(release.count("missing release pages"), 2)
        packages, publish = release.split("\n  release:\n")
        self.assertIn("PACKAGE_ONLY: ${{ inputs.package_only }}", packages)
        self.assertIn("args+=(--package-only)", packages)
        self.assertNotIn("contents: write", packages)
        self.assertNotIn("gh release create", packages)
        self.assertIn("!inputs.package_only", publish.split("runs-on:")[0])
        for forbidden in ("\n  push:", "--latest", "--draft=false", "--cleanup-tag",
                          "packages: write", "NOTARY_KEY", "DEVELOPER_ID", "release delete"):
            self.assertNotIn(forbidden, release)
        for job in ("macos-package", "windows-installer", "linux-client", "android-package",
                    "ios-package", "relay-docker", "linux-packages"):
            self.assertIn(f"needs.{job}.result == 'success'", release)
        for workflow in workflows.glob("*.yml"):
            source = workflow.read_text()
            if workflow.name not in {"release.yml", "promote.yml"}:
                self.assertNotIn("contents: write", source)
                if workflow.name != "relay-image.yml":
                    self.assertNotIn("packages: write", source)
                self.assertNotIn("gh release create", source)

    def test_promotion_requires_same_stable_base_and_inventory(self):
        tag, rev, digest = "v0.8.7", "7" * 40, "sha256:" + "d" * 64
        record = dict(schema=1, targets=["relay"], previous="v0.8.5", tag=tag, revision=rev, build=275,
                      assets={"relay": "sha256:test"})
        stable = dict(tag_name="v0.8.5", draft=False, prerelease=False)
        draft = dict(id=52, tag_name=tag, draft=True, prerelease=True,
                     assets=[dict(name=candidate.INDEX, digest=digest), dict(name="relay", digest="sha256:test")])
        def verify(data, releases):
            return promote.validate(data, releases, tag, rev, "Build-Number: 275", digest, True)
        self.assertEqual(verify(record, [stable, draft]), 52)
        with self.assertRaises(ValueError):
            verify(record, [stable, draft, dict(stable, tag_name="v0.8.6")])
        for change in [dict(revision="8"*40), dict(build=274), dict(targets=["foreign"]), dict(assets={})]:
            with self.assertRaises(ValueError):
                verify({**record, **change}, [stable, draft])
