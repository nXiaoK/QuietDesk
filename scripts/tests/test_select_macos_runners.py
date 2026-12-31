import importlib.util
import os
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "select-macos-runners.py"
SPEC = importlib.util.spec_from_file_location("select_macos_runners", SCRIPT)
scheduler = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(scheduler)
APPROVED = {"approval_policy": "all_external_contributors"}
REPO = "owner/QuietDesk"


def runner(suffix, *capabilities, status="online", busy=False, arch="ARM64", include_name=True):
    name = f"quietdesk-mac-{suffix}"
    labels = ["self-hosted", "macOS", arch, *capabilities]
    if include_name:
        labels.append(name)
    return {"name": name, "status": status, "busy": busy, "labels": [{"name": label} for label in labels]}


class MacOSRunnerTests(unittest.TestCase):
    def test_parallel_jobs_use_distinct_idle_compatible_runners(self):
        inventory = [
            {"runners": [runner("signing", "quietdesk-macos-signing"), runner("busy", busy=True)]},
            {"runners": [runner("standard", "quietdesk-android"), runner("android", "quietdesk-android"),
                         runner("offline", status="offline"),
                         runner("wrong-arch", arch="X64"), runner("untargetable", include_name=False)]},
        ]
        with patch.dict(os.environ, {"GH_TOKEN": "test-token"}), patch.object(
            scheduler, "gh_api", side_effect=[APPROVED, inventory],
        ):
            routes = scheduler.select(["check", "package:quietdesk-macos-signing", "android:quietdesk-android", "ios"], REPO)
        self.assertEqual(routes, {
            "check": ["self-hosted", "macos", "arm64", "quietdesk-mac-android"],
            "package": ["self-hosted", "macos", "arm64", "quietdesk-mac-signing", "quietdesk-macos-signing"],
            "android": ["self-hosted", "macos", "arm64", "quietdesk-mac-standard", "quietdesk-android"],
        })

    def test_headless_runner_remains_available_for_non_gui_work(self):
        jobs = ["check:quietdesk-gui", "windows-cross"]
        headless = runner("standard")
        routes = scheduler.allocate(jobs, [headless])
        self.assertEqual(routes, {"windows-cross": ["self-hosted", "macos", "arm64", "quietdesk-mac-standard"]})
        routes = scheduler.allocate(jobs, [runner("desktop", "quietdesk-gui"), headless])
        self.assertEqual(routes["check"][-2:], ["quietdesk-mac-desktop", "quietdesk-gui"])
        self.assertEqual(routes["windows-cross"][-1], "quietdesk-mac-standard")

    def test_dedicated_signing_machine_never_runs_generic_jobs(self):
        machine = runner("private", "quietdesk-release-signing", "quietdesk-macos-signing")
        self.assertEqual(scheduler.allocate(["check", "macos-package:quietdesk-macos-signing"], [machine]), {})

    def test_busy_or_missing_capability_uses_hosted(self):
        inventory = [{"runners": [runner("standard"), runner("android", "quietdesk-android", busy=True)]}]
        with patch.dict(os.environ, {"GH_TOKEN": "test-token"}), patch.object(
            scheduler, "gh_api", side_effect=[APPROVED, inventory],
        ):
            self.assertEqual(scheduler.select(["android:quietdesk-android"], REPO), {})

    def test_approval_policy_is_required_before_runner_discovery(self):
        with patch.dict(os.environ, {"GH_TOKEN": "test-token"}), patch.object(
            scheduler, "gh_api", return_value={"approval_policy": "first_time_contributors"},
        ) as api:
            self.assertEqual(scheduler.select(["check"], REPO), {})
            api.assert_called_once_with(f"repos/{REPO}/actions/permissions/fork-pr-contributor-approval")

    def test_unavailable_credentials_or_api_use_hosted(self):
        with patch.object(scheduler, "gh_api", side_effect=subprocess.TimeoutExpired("gh", 10)) as api:
            with patch.dict(os.environ, {"GH_TOKEN": ""}):
                self.assertEqual(scheduler.select(["check"], REPO), {})
                api.assert_not_called()
            with patch.dict(os.environ, {"GH_TOKEN": "test-token"}):
                self.assertEqual(scheduler.select(["check"], REPO), {})


if __name__ == "__main__":
    unittest.main()
