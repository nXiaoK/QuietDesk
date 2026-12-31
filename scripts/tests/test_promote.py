import hashlib
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import promote


class PromotionTests(unittest.TestCase):
    def replace(self, target, name, **kwargs):
        stub = patch.object(target, name, **kwargs)
        self.addCleanup(stub.stop)
        return stub.start()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        record = dict(schema=1, tag="v0.8.9", revision="c"*40, build=277, previous="",
                      targets=sorted(promote.TARGETS), assets={"package": "sha256:" + "a"*64})
        self.index = json.dumps(record).encode()
        digest = "sha256:" + hashlib.sha256(self.index).hexdigest()
        self.release = dict(id=41, tag_name=record["tag"], draft=False, prerelease=True,
                            assets=[dict(name=promote.INDEX, digest=digest),
                                    dict(name="package", digest=record["assets"]["package"])])
        env = patch.dict(os.environ, GITHUB_REPOSITORY="nXiaoK/QuietDesk", RELEASE_TAG=record["tag"],
                         REVIEW_DIGEST=digest, RUNNER_TEMP=temp.name, RELEASE_STAGE="stable",
                         CONFIRM_LATEST="true", STABLE_AUTHORIZED="true")
        env.start()
        self.addCleanup(env.stop)
        self.replace(promote, "git", side_effect=lambda *args: record["revision"]
                     if args[-1].endswith("^{commit}") else "d"*40)
        self.replace(promote, "annotation", return_value="Build-Number: 277")
        self.history = self.replace(promote, "release_history", return_value=[self.release])
        self.http = self.replace(promote, "HTTPSConnection")
        self.response = self.http.return_value.getresponse.return_value
        self.response.status = 200
        self.response.read.return_value = b"signed policy"
        gate = runpy.run_path(str(ROOT / "scripts/check-rollout.py"))
        self.review = Mock(return_value={"platforms": {p: {"expiresAt": 2**40}
                            for p in gate["release"]["CLIENT_TARGETS"]}})
        self.replace(promote.runpy, "run_path", return_value={**gate, "review": self.review})
        self.patches = []

        def command(args, check):
            if "PATCH" in args:
                self.patches.append(args)
            elif "--output" in args:
                args[-1].write_bytes(self.index)
            else:
                self.assertEqual(args[0:4], ["gh", "release", "download", record["tag"]])
                self.assertIn("--skip-existing", args)

        self.run = self.replace(promote.subprocess, "run", side_effect=command)
        self.query = self.replace(promote.subprocess, "check_output",
                                  side_effect=["d"*40, json.dumps(dict(self.release, prerelease=False)), '{"id":41}'])

    def test_draft_only_becomes_a_prerelease(self):
        os.environ.update(RELEASE_STAGE="prerelease", CONFIRM_LATEST="false")
        self.history.return_value = [dict(self.release, draft=True)]
        self.query.side_effect = ["d"*40, json.dumps(self.release)]
        promote.main()
        self.http.assert_not_called()
        self.review.assert_not_called()
        self.assertIn("prerelease=true", self.patches[0])
        self.assertIn("make_latest=false", self.patches[0])

    def test_stable_checks_five_public_policies_and_latest(self):
        promote.main()
        self.assertEqual(self.http.call_count, 5)
        self.http.assert_called_with("desk.xiaok.eu.org", timeout=15)
        paths = {call.args for call in self.http.return_value.request.call_args_list}
        self.assertEqual(paths, {("GET", f"/api/v1/updates/stable/{p}.json")
                                 for p in ("ios", "macos", "linux", "android", "windows")})
        self.assertEqual(self.review.call_args.args[4], "transition")
        self.assertEqual(self.history.call_count, 2)
        self.assertIn("prerelease=false", self.patches[0])
        self.assertIn("make_latest=true", self.patches[0])
        self.assertEqual(self.query.call_args.args[0][-1], "repos/nXiaoK/QuietDesk/releases/latest")

    def test_invalid_dispatch_stops_before_remote_use(self):
        for change in (dict(STABLE_AUTHORIZED="false"), dict(CONFIRM_LATEST="false"),
                       dict(RELEASE_STAGE="prerelease"), dict(RELEASE_STAGE="unknown")):
            with self.subTest(change=change), patch.dict(os.environ, change), self.assertRaises(ValueError):
                promote.main()
        self.run.assert_not_called()

    def test_draft_cannot_skip_prerelease(self):
        self.release["draft"] = True
        with self.assertRaisesRegex(ValueError, "release state"):
            promote.main()
        self.http.assert_not_called()
        self.assertFalse(self.patches)

    def test_policy_must_be_available_without_redirect_and_fit_size_limit(self):
        for status, body in [(302, b"url"), (404, b"missing"), (200, b""), (200, bytes(65537))]:
            self.response.status = status
            self.response.read.return_value = body
            with self.subTest(status=status), self.assertRaisesRegex(ValueError, "stable rollout policy"):
                promote.main()
        self.assertFalse(self.patches)

    def test_review_failure_or_expiry_prevents_promotion(self):
        self.review.side_effect = [ValueError("rejected"), {"platforms": {"ios": {"expiresAt": 1}}}]
        with self.assertRaisesRegex(ValueError, "rejected"):
            promote.main()
        with self.assertRaisesRegex(ValueError, "expired"):
            promote.main()
        self.assertFalse(self.patches)

    def test_changed_release_or_tag_blocks_publication(self):
        self.history.side_effect = [[self.release], [dict(self.release, id=42)], [self.release], [self.release]]
        with self.assertRaisesRegex(ValueError, "ID changed"):
            promote.main()
        self.query.side_effect = ["e"*40]
        with self.assertRaisesRegex(ValueError, "tag changed"):
            promote.main()
        self.assertFalse(self.patches)

    def test_must_confirm_latest_after_patch(self):
        self.query.side_effect = ["d"*40, json.dumps(dict(self.release, prerelease=False)), '{"id":42}']
        with self.assertRaisesRegex(ValueError, "Latest"):
            promote.main()
        self.assertEqual(len(self.patches), 1)
