import contextlib
import importlib.util
import io
import pathlib
import sys
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "Scripts" / "checks" / "check_file_length.py"
SPEC = importlib.util.spec_from_file_location("check_file_length", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class BudgetTests(unittest.TestCase):
    # A file above the trigger is allowed only up to the ceiling FILE_BUDGETS records for it. The ceiling is a reviewed
    # number that may move up or down; the script fails only on a missing ceiling or an exceeded one.

    BIG = "Sources/App/Big.swift"

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)
        (self.root / "Sources").mkdir()
        self.saved = (MODULE.ROOT, MODULE.SCAN_DIR, MODULE.FILE_BUDGETS)
        MODULE.ROOT = self.root
        MODULE.SCAN_DIR = self.root / "Sources"

    def tearDown(self):
        MODULE.ROOT, MODULE.SCAN_DIR, MODULE.FILE_BUDGETS = self.saved
        self._tmp.cleanup()

    def write(self, rel: str, lines: int, header: str = ""):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(header + "".join(f"let value{i} = {i}\n" for i in range(lines)), encoding="utf-8")

    def run_check(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = MODULE.scan()
        return code, out.getvalue(), err.getvalue()

    def test_a_budgeted_file_within_its_ceiling_passes_and_the_summary_reports_the_over_trigger_lines(self):
        MODULE.FILE_BUDGETS = {self.BIG: 450}
        self.write(self.BIG, 450)
        code, out, err = self.run_check()
        self.assertEqual(0, code, err)
        self.assertIn("1 over the 400-line trigger within budget, holding 450 of 450 effective lines", out)

    def test_a_budgeted_file_over_its_ceiling_is_told_to_split_or_raise_the_budget(self):
        MODULE.FILE_BUDGETS = {self.BIG: 430}
        self.write(self.BIG, 450)
        code, _, err = self.run_check()
        self.assertEqual(1, code)
        self.assertIn("450 effective lines, over its recorded budget of 430", err)
        self.assertIn("split it, or raise the budget in FILE_BUDGETS", err)

    def test_a_file_over_the_trigger_without_a_recorded_budget_fails(self):
        MODULE.FILE_BUDGETS = {}
        self.write(self.BIG, 450)
        code, _, err = self.run_check()
        self.assertEqual(1, code)
        self.assertIn("over the 400-line trigger with no recorded budget", err)
        self.assertIn("split it, or add a budget to FILE_BUDGETS", err)

    def test_a_marker_reason_does_not_replace_the_recorded_budget(self):
        MODULE.FILE_BUDGETS = {}
        self.write(self.BIG, 450, header="// file-length-exempt: one cohesive type\n")
        code, _, err = self.run_check()
        self.assertEqual(1, code)
        self.assertIn("no recorded budget", err)
        self.assertIn("marker records the reason, not the ceiling", err)

    def test_a_marked_file_with_a_budget_passes_and_is_named_as_marked(self):
        MODULE.FILE_BUDGETS = {self.BIG: 450}
        self.write(self.BIG, 450, header="// file-length-exempt: one cohesive type\n")
        code, out, err = self.run_check()
        self.assertEqual(0, code, err)
        self.assertIn("budget(marker): Sources/App/Big.swift (450/450 lines)", out)
        self.assertIn("1 with an in-file reason", out)

    def test_a_file_under_the_trigger_needs_no_budget(self):
        MODULE.FILE_BUDGETS = {}
        self.write(self.BIG, 300)
        code, out, err = self.run_check()
        self.assertEqual(0, code, err)
        self.assertIn("0 over the 400-line trigger within budget", out)

    def test_a_file_under_the_trigger_may_keep_its_recorded_budget(self):
        MODULE.FILE_BUDGETS = {self.BIG: 450}
        self.write(self.BIG, 300)
        code, _, err = self.run_check()
        self.assertEqual(0, code, err)

    def test_a_budget_entry_for_a_file_that_is_not_checked_fails(self):
        MODULE.FILE_BUDGETS = {"Sources/App/Gone.swift": 450}
        code, _, err = self.run_check()
        self.assertEqual(1, code)
        self.assertIn("FILE_BUDGETS names a file that is not a checked Swift source", err)

    def test_a_marker_without_a_reason_fails_even_with_a_budget(self):
        MODULE.FILE_BUDGETS = {self.BIG: 450}
        self.write(self.BIG, 450, header="// file-length-exempt:\n")
        code, _, err = self.run_check()
        self.assertEqual(1, code)
        self.assertIn("file-length-exempt marker is missing a reason", err)


if __name__ == "__main__":
    unittest.main()
