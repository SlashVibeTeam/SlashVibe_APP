import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class DocumentationChecks(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.script = root / "Scripts/checks/check_docs.py"
        self.script.parent.mkdir(parents=True)
        shutil.copy(Path(__file__).resolve().parents[2] / "Scripts/checks/check_docs.py", self.script)
        self.adr = root / "docs/adr"
        archive = self.adr / "archive"
        archive.mkdir(parents=True)
        (self.adr / "README.md").write_text("## Reading order\n[History](archive/README.md)")
        (archive / "README.md").write_text("## Reading order\n[Past](0001-old.md)")
        self.old = archive / "0001-old.md"
        self.sections = "\n## Context\n## Decision\n## Consequences\n"
        self.old.write_text("# 0001 Old\n\n> Archived — See [replacement](../0002-new.md)." + self.sections)
        self.active = self.adr / "0002-new.md"
        self.active.write_text("# 0002 New\n" + self.sections)

    def check(self, *args):
        return subprocess.run([sys.executable, str(self.script), *args], capture_output=True, text=True)

    def test_history_can_point_to_its_successor(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_active_rules_cannot_send_readers_to_retired_decisions(self):
        for link in ("[past](archive/0001-old.md)", "[[adr/archive/0001-old]]"):
            with self.subTest(link=link):
                self.active.write_text("# 0002 New\n" + self.sections + link)
                result = self.check()
                self.assertEqual(result.returncode, 1)
                self.assertIn("active contract", result.stdout)

    def test_retirement_requires_a_reason_even_in_report_mode(self):
        self.old.write_text("# 0001 Old\n> Archived — " + self.sections)
        self.assertEqual(self.check().returncode, 1)
        report = self.check("--report")
        self.assertEqual(report.returncode, 0)
        self.assertIn("explain retirement", report.stdout)

    def test_retired_number_cannot_be_reused(self):
        (self.adr / "0001-other.md").write_text("# 0001 Other\n" + self.sections)
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("duplicate ADR 0001", result.stdout)

    def test_active_decision_cannot_claim_to_be_archived(self):
        self.active.write_text("# 0002 New\n\n> Archived — Retired." + self.sections)
        self.assertIn("move retired decisions", self.check().stdout)

    def test_title_and_filename_identify_the_same_decision(self):
        self.active.write_text("# 0003 New\n" + self.sections)
        self.assertIn("title must start with # 0002", self.check().stdout)

    def test_reference_metadata_cannot_hide_a_duplicate_decision(self):
        (self.adr / "0001-other.md").write_text(
            "---\nkind: reference\n---\n# 0001 Other\n" + self.sections
        )
        result = self.check()
        self.assertIn("remove front matter", result.stdout)
        self.assertIn("duplicate ADR 0001", result.stdout)
