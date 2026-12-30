import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import candidate
import local_release as release


class LocalReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.meta = dict(version="0.8.5", build=273, revision="f"*40, mode="candidate")
        for name in release.asset_names(self.meta):
            (self.directory / name).write_bytes(b"fixture")
        self.record = release.inventory(self.meta, self.directory, "")
        self.tag = self.record["tag"]
        self.index = self.directory / candidate.INDEX
        self.index.write_text(json.dumps(self.record))
        self.expected = candidate.digest(self.index)
        self.draft = dict(tag_name=self.tag, draft=True, prerelease=True, id=11, assets=[
            {"name": p.name, "digest": candidate.digest(p)} for p in self.directory.iterdir()])

    def test_android_build_tools_and_signers(self):
        for version in ("9.0.0", "36.0.0", "37.0.0"):
            path = self.directory / "build-tools" / version
            path.mkdir(parents=True)
            for binary in ("aapt2", "apksigner"):
                (path / binary).touch()
        env = {"ANDROID_HOME": str(self.directory)}
        self.assertEqual(release.feeds.signing_tools(env).name, "37.0.0")
        env["QUIETDESK_ANDROID_BUILD_TOOLS"] = "36.0.0"
        self.assertEqual(release.feeds.signing_tools(env).name, "36.0.0")
        for format in ("Signer #1", "V3.0 Signer:", "V2 Signer:"):
            output = format + " certificate SHA-256 digest: " + "A"*64
            self.assertEqual(release.feeds.android_signers(output), {"a"*64})
        self.assertEqual(release.feeds.android_signers("bogus"), set())

    def test_history_only_accepts_explicit_empty_first_page(self):
        with patch.object(release, "gh", return_value="[[]]"):
            self.assertEqual(release.history(), [])
        for bad in ("null", "[]", "[[], []]", "[[{}]]"):
            with self.subTest(payload=bad), patch.object(release, "gh", return_value=bad):
                with self.assertRaises(ValueError):
                    release.history()

    def test_signing_requires_complete_candidate(self):
        for meta in (self.meta, dict(self.meta, mode="preview")):
            with self.subTest(mode=meta["mode"]), patch.object(release.feeds, "sign") as sign:
                with patch.object(release.packages, "OUTPUT", self.directory), \
                     patch.object(release.packages, "WORK", self.directory):
                    with self.assertRaises(ValueError):
                        release.seal(meta, "", None)
                    sign.assert_not_called()
        with self.assertRaisesRegex(ValueError, "signing key"):
            release.feeds.sign(self.directory, self.meta, None)

    def test_missing_corrupt_extra_and_linked_files_fail_before_network(self):
        payload = self.directory / "QuietDesk-0.8.5-Source.zip"
        extra = self.directory / "unreviewed.txt"
        with patch.object(release, "git", side_effect=lambda _, cmd, *args: "" if cmd == "status" else "f"*40), \
             patch.object(release, "gh") as gh:
            def rejected(expected):
                with self.assertRaises(ValueError):
                    release.transfer("draft", self.directory, self.tag, expected)
                gh.assert_not_called()
            rejected("sha256:" + "1"*64)
            extra.write_text("unexpected")
            rejected(self.expected)
            extra.unlink()
            payload.write_text("changed")
            rejected(self.expected)
            payload.unlink()
            rejected(self.expected)
            payload.symlink_to(self.index)
            rejected(self.expected)

    def test_partial_draft_only_uploads_missing_reviewed_assets(self):
        pending = self.draft["assets"][0]
        partial = dict(self.draft, assets=self.draft["assets"][1:])
        with patch.object(release, "gh", side_effect=["", json.dumps(self.draft)]) as gh:
            release.upload(self.directory, self.record, self.expected, partial)
        cmd = gh.call_args_list[0].args
        self.assertEqual(cmd[:3], ("release", "upload", self.tag))
        self.assertEqual(cmd[-1], self.directory / pending["name"])
        self.assertNotIn("--clobber", cmd)
        self.assertEqual(len(cmd), 6)

    def test_conflicting_draft_is_never_overwritten(self):
        for change in ({"draft": False}, {"prerelease": False}, {"tag_name": "v0.8.6"},
                       {"assets": [{"name": "unknown", "digest": self.expected}]},
                       {"assets": [{"name": candidate.INDEX, "digest": "stale"}]}):
            with self.subTest(change=change), patch.object(release, "gh") as gh:
                with self.assertRaises(ValueError):
                    release.upload(self.directory, self.record, self.expected, {**self.draft, **change})
                gh.assert_not_called()

    def test_first_draft_creates_verified_tag_without_publishing(self):
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), \
             patch.object(release, "reserve") as reserve, \
             patch.object(release, "history", side_effect=[[], [self.draft]]), \
             patch.object(release, "gh", side_effect=["", json.dumps(self.draft)]) as gh:
            release.transfer("draft", self.directory, self.tag, self.expected)
        reserve.assert_called_once_with(self.record, self.expected, True)
        cmd = gh.call_args_list[0].args
        for required in ("--draft", "--prerelease", "--verify-tag"):
            self.assertIn(required, cmd)
        self.assertNotIn("--latest", cmd)

    def test_tag_verification_rejects_remote_drift(self):
        rev = self.record["revision"]
        message = f"QuietDesk {self.tag}\n\nBuild-Number: 273\nLocal-Inventory: {self.expected}"
        ref = f"refs/tags/{self.tag}"
        local = "1" * 40
        for upstream in (local, "2" * 40):
            commands = {
                ("status", "--porcelain"): "",
                ("rev-parse", "--is-shallow-repository"): "false",
                ("ls-remote", "--refs", "--tags", "origin"): upstream + "\t" + ref,
                ("for-each-ref", "--format=%(objectname) %(refname)", "refs/tags/"): local + " " + ref,
                ("rev-parse", ref + "^{commit}"): rev,
                ("rev-parse", ref): local,
            }
            with patch.object(release, "git", side_effect=lambda _, *a: commands[a]), \
                 patch.object(release, "annotation", return_value=message):
                if local == upstream:
                    self.assertEqual(release.reserve(self.record, self.expected, False), message)
                else:
                    with self.assertRaisesRegex(ValueError, "annotated tag"):
                        release.reserve(self.record, self.expected, False)

    def test_stable_requires_exact_latest_after_policy_review(self):
        prerelease = dict(self.draft, draft=False)
        stable = dict(prerelease, prerelease=False)
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), \
             patch.object(release, "reserve", return_value="Build-Number: 273"), \
             patch.object(release, "history", return_value=[prerelease]), \
             patch.object(release.packages, "WORK", self.directory), \
             patch.object(release.runpy, "run_path", return_value={"review": lambda *args: None}), \
             patch.object(release, "gh", side_effect=["", json.dumps(stable), '{"id":12}']) as gh:
            with self.assertRaisesRegex(ValueError, "latest"):
                release.transfer("stable", self.directory, self.tag, self.expected, self.directory)
        self.assertIn("make_latest=true", gh.call_args_list[0].args)

    def test_wrong_remote_refused(self):
        with patch.object(release, "gh", return_value='{"id": 42}') as gh:
            with self.assertRaisesRegex(ValueError, "Wrong release repository"):
                release.verify_origin(self.record)
            gh.assert_called_once_with("api", release.API)

    def test_older_candidate_refused_before_reserving_tag(self):
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), patch.object(release, "reserve") as reserve, \
             patch.object(release, "history", return_value=[dict(self.draft, draft=False, prerelease=False)]):
            with self.assertRaisesRegex(ValueError, "baseline"):
                release.transfer("draft", self.directory, self.tag, self.expected)
            reserve.assert_not_called()

    def test_prerelease_keeps_latest_and_compares_digests(self):
        published = dict(self.draft, draft=False)
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), \
             patch.object(release, "reserve", return_value="Build-Number: 273"), \
             patch.object(release, "history", return_value=[self.draft]), \
             patch.object(release, "gh", side_effect=["", json.dumps(published)]) as gh:
            release.transfer("publish", self.directory, self.tag, self.expected)
        cmd = gh.call_args_list[0].args
        self.assertIn("prerelease=true", cmd)
        self.assertIn("make_latest=false", cmd)
        self.assertNotIn("upload", cmd)

    def test_stable_requires_rollout_review(self):
        published = dict(self.draft, draft=False)
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), \
             patch.object(release, "reserve", return_value="Build-Number: 273"), \
             patch.object(release, "history", return_value=[published]), \
             patch.object(release, "gh") as gh:
            with self.assertRaisesRegex(ValueError, "policies"):
                release.transfer("stable", self.directory, self.tag, self.expected)
            gh.assert_not_called()

    def test_updated_remote_digest_blocks_promotion(self):
        changed = dict(self.draft, assets=self.draft["assets"][:-1])
        with patch.object(release, "checked_release", return_value=self.record), \
             patch.object(release, "verify_origin"), \
             patch.object(release, "reserve", return_value="Build-Number: 273"), \
             patch.object(release, "history", side_effect=[[self.draft], [changed]]), \
             patch.object(release, "gh") as gh:
            with self.assertRaisesRegex(ValueError, "digests"):
                release.transfer("publish", self.directory, self.tag, self.expected)
            gh.assert_not_called()
