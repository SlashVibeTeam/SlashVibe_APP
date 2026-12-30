"""The test runners against a stand-in xcodebuild, in a copy of the scripts: nothing is built or launched."""

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
TEST_HOST_ID = "ai.slashvibe.desktop.testhost"
INSTALLED_APP_ID = "ai.slashvibe.desktop"
COPIED = (
    "Scripts/testing/run_tests.sh",
    "Scripts/testing/run_single_test.sh",
    "Scripts/testing/suite_selection.py",
    "Scripts/testing/phase_monitor.py",
    "Scripts/testing/test_summary.py",
    "Scripts/lib/test-run-common.zsh",
    "Scripts/lib/signing.zsh",
    "Config/TestHost.xcconfig",
)
PRE_CHECKS = (
    "check-layer-boundaries", "check_localization", "check_file_length", "check_agent_onboarding",
    "check_test_budget", "check_test_placement", "check_docs", "check_design_tokens",
)
# Answers the build settings query from settings.json (failing when there is none) and records every other call.
XCODEBUILD = f"""#!{sys.executable}
import pathlib, sys
root = pathlib.Path(__file__).resolve().parents[1]
if "-showBuildSettings" in sys.argv:
    settings = root / "settings.json"
    if not settings.exists():
        sys.exit("xcodebuild: error: the project cannot be read")
    print(settings.read_text())
else:
    with open(root / "runs.log", "a") as log:
        log.write(" ".join(sys.argv[1:]) + "\\n")
"""


class WithoutBuildingRuns(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        for relative in COPIED:
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(REPO / relative, target)
        for name in PRE_CHECKS:
            self.executable(f"Scripts/checks/{name}.sh", "#!/bin/sh\nexit 0\n")
        self.executable("bin/xcodebuild", XCODEBUILD)
        self.write("SlashVibe.xcodeproj/project.pbxproj", "")
        for target, suite in (("SlashVibeLogicTests", "LogicSampleTests"), ("SlashVibeTests", "HostedSampleTests")):
            self.write(f"Tests/{target}/Sample/{suite}.swift", f"@Suite\nstruct {suite} {{\n    @Test func a() {{}}\n}}\n")
        self.products = self.root / "Products/Debug"
        self.write("settings.json", json.dumps([{
            "target": "SlashVibe",
            "buildSettings": {"BUILT_PRODUCTS_DIR": str(self.products), "WRAPPER_NAME": "SlashVibe.app"},
        }]))

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def executable(self, relative, text):
        self.write(relative, text).chmod(0o755)

    def build_host(self, identifier):
        contents = self.products / "SlashVibe.app/Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))

    def run_script(self, name, *args):
        env = {key: value for key, value in os.environ.items() if not key.startswith(("SLASHVIBE_", "XCODE_"))}
        env.update(
            PATH=f"{self.root / 'bin'}{os.pathsep}{env['PATH']}",
            ZDOTDIR=str(self.root),  # keeps a personal .zshenv from putting another xcodebuild first
            SLASHVIBE_TEST_STALL_SECONDS="0",
            SLASHVIBE_TEST_STARTUP_STALL_SECONDS="0",
            SLASHVIBE_TEST_PHASE_TIMEOUT_SECONDS="0",
        )
        return subprocess.run(
            [str(self.root / "Scripts/testing" / name), *args], env=env, capture_output=True, text=True, timeout=120)

    def started_runs(self):
        log = self.root / "runs.log"
        return log.read_text().splitlines() if log.exists() else []

    def assert_refused(self, result):
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("without --without-building", output)
        self.assertEqual(self.started_runs(), [], output)

    def assert_ran(self, result, count):
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(len(self.started_runs()), count, output)

    def test_no_test_starts_when_the_host_carries_the_installed_apps_identifier(self):
        self.build_host(INSTALLED_APP_ID)
        self.assert_refused(self.run_script("run_tests.sh", "--without-building"))

    def test_a_single_hosted_test_does_not_start_under_the_installed_apps_identifier(self):
        self.build_host(INSTALLED_APP_ID)
        self.assert_refused(self.run_script(
            "run_single_test.sh", "--without-building", "SlashVibeTests/HostedSampleTests/a"))

    def test_no_test_starts_when_the_host_cannot_be_located(self):
        (self.root / "settings.json").unlink()
        self.assert_refused(self.run_script("run_tests.sh", "--without-building"))

    def test_products_of_the_test_host_run_without_building(self):
        self.build_host(TEST_HOST_ID)
        self.assert_ran(self.run_script("run_tests.sh", "--without-building"), 2)

    def test_a_hostless_run_ignores_the_host_app(self):
        self.build_host(INSTALLED_APP_ID)
        self.assert_ran(self.run_script("run_tests.sh", "--without-building", "--filter", "LogicSample"), 1)

    def test_a_single_hostless_test_needs_no_host_app(self):
        (self.root / "settings.json").unlink()
        self.assert_ran(self.run_script(
            "run_single_test.sh", "--without-building", "SlashVibeLogicTests/LogicSampleTests/a"), 1)

    def test_the_shards_of_a_sharded_run_are_not_stopped(self):
        (self.root / "settings.json").unlink()
        result = self.run_script("run_tests.sh", "--shards", "2")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any("-only-testing:SlashVibeLogicTests" in run or "-skip-testing:" in run
                            for run in self.started_runs()), self.started_runs())

    def test_missing_products_are_left_to_xcodebuild_to_report(self):
        self.assert_ran(self.run_script(
            "run_single_test.sh", "--without-building", "SlashVibeTests/HostedSampleTests/a"), 1)


if __name__ == "__main__":
    unittest.main()
