import ast
import contextlib
import dataclasses
import importlib.util
import io
import pathlib
import sys
import types
import unittest
from unittest import mock

E2E = pathlib.Path(__file__).resolve().parents[2] / "Tests" / "E2E"
sys.path.insert(0, str(E2E))
SPEC = importlib.util.spec_from_file_location("e2e_runner", E2E / "runner.py")
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)
from harness import agent_harness  # noqa: E402
from scenarios.loader import ScenarioCase  # noqa: E402
sys.path.pop(0)


def harness(name, *, scenario=True, installed=True):
    """A harness with nothing behind it: whether it has a scenario and whether its program is installed is all that matters."""
    program = agent_harness.Program(
        f"the {name} program",
        lambda: f"/usr/bin/{name}" if installed else None,
        lambda found: "1.0")
    return agent_harness.AgentHarness(
        name=name, agent="some-agent", program=program, setup=f"what {name} puts together",
        scenario="what is verified" if scenario else None,
        why_no_scenario="" if scenario else "no scenario is written for it yet",
        start=(lambda sandbox: (None, None)) if scenario else None)


class HarnessPlanTest(unittest.TestCase):
    # The end-to-end run is on demand: the plan says what will run and what will not before anything does.
    def setUp(self):
        self.saved = MODULE.HARNESSES
        MODULE.HARNESSES = {
            "ready": harness("ready"),
            "no-scenario": harness("no-scenario", scenario=False),
            "not-installed": harness("not-installed", installed=False),
        }

    def tearDown(self):
        MODULE.HARNESSES = self.saved

    def plan(self, requested):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            plan = MODULE.print_plan(MODULE.selected_harnesses(requested), requested is not None)
        return plan, out.getvalue()

    def test_without_a_request_every_harness_with_a_scenario_is_selected(self):
        selected = [h.name for h in MODULE.selected_harnesses(None)]
        self.assertEqual(["ready", "not-installed"], selected)

    def test_the_plan_says_what_each_running_harness_puts_together(self):
        (running, held), out = self.plan(["ready"])
        self.assertEqual(["ready"], [h.name for h in running])
        self.assertEqual([], held)
        for line in ("harnesses that will run:", "ready (some-agent)", "drives: the ready program 1.0",
                     "for real: what ready puts together", "replaced:", "scenario: what is verified"):
            self.assertIn(line, out)
        self.assertIn("no-scenario (some-agent), not-installed (some-agent): not selected", out)

    def test_a_harness_nobody_asked_for_is_skipped_with_its_reason(self):
        (running, held), out = self.plan(None)
        self.assertEqual(["ready"], [h.name for h in running])
        self.assertEqual(["not-installed"], [h.name for h, _ in held])
        self.assertIn("it drives the not-installed program, which is not installed", out)
        self.assertIn("— not asked for, so skipped", out)

    def test_a_harness_kept_out_by_its_own_obstacle_is_held_and_names_it(self):
        # Whatever keeps a harness out, the plan says it: an agent program can be installed and still be unusable.
        blocked = dataclasses.replace(harness("ready"), held_reason=lambda: "the desktop app is running; quit it")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            running, held = MODULE.print_plan([blocked], True)
        self.assertEqual([], running)
        self.assertEqual(["the desktop app is running; quit it"], [reason for _, reason in held])
        self.assertIn("ready (some-agent): the desktop app is running; quit it", out.getvalue())

    def test_a_harness_that_was_asked_for_is_reported_not_skipped(self):
        (running, held), out = self.plan(["no-scenario", "not-installed"])
        self.assertEqual([], running)
        self.assertEqual(["no-scenario", "not-installed"], [h.name for h, _ in held])
        self.assertIn("no-scenario (some-agent): no scenario is written for it yet", out)
        self.assertNotIn("not asked for, so skipped", out)

    def test_the_verdict_is_incomplete_when_an_asked_for_harness_could_not_run(self):
        held = [("no-scenario", "no scenario is written for it yet")]
        self.assertEqual("INCOMPLETE", MODULE.verdict([], held))
        self.assertEqual("PASS", MODULE.verdict([], []))
        self.assertEqual("FAIL", MODULE.verdict(["ready"], held))

    def test_a_run_whose_asked_for_harnesses_cannot_run_ends_with_an_incomplete_verdict(self):
        out = io.StringIO()
        with mock.patch.object(MODULE, "missing_app_prerequisites", return_value=[]), contextlib.redirect_stdout(out):
            code = MODULE.main(["--harnesses", "no-scenario"])
        self.assertEqual(2, code)
        lines = [line for line in out.getvalue().splitlines() if line]
        self.assertEqual("nothing to run.", lines[-3])
        self.assertEqual("asked for, not run: no-scenario — no scenario is written for it yet", lines[-2])
        self.assertEqual("RESULT: INCOMPLETE (0 harnesses run, 0.0s); 1 asked-for harness did not run", lines[-1])

    def test_an_unknown_harness_is_refused_before_anything_runs(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code = MODULE.main(["--harnesses", "ready,nope"])
        self.assertEqual(2, code)
        self.assertIn("unknown harness: nope (known: ready, no-scenario, not-installed)", err.getvalue())

    def test_scenario_selection_rejects_empty_unknown_and_mismatched_requests_before_setup(self):
        self.set_cases()
        for args, message in (
            (["--scenarios", " , "], "at least one scenario"),
            (["--harnesses", ""], "at least one harness"),
            (["--scenarios", "single,typo"], "unknown scenario for the selected harnesses: typo"),
            (["--list", "--scenarios", "typo"], "unknown scenario"),
            (["--harnesses", "ready", "--scenarios", "single,held"], "selected harnesses: held"),
            (["--harnesses", "ready,not-installed", "--scenarios", "single"], "requested harness: not-installed"),
        ):
            with self.subTest(args=args), mock.patch.object(MODULE, "missing_app_prerequisites") as prerequisites, \
                    mock.patch.object(MODULE, "Run") as run, contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(2, MODULE.main(args))
                self.assertIn(message, err.getvalue())
                prerequisites.assert_not_called()
                run.assert_not_called()

    def set_cases(self):
        for name, ids in (("ready", ("single", "multiple")), ("not-installed", ("held", "unused"))):
            cases = tuple(ScenarioCase(id=case, harness=name, summary=case, sessions=(), steps=(),
                                       source=pathlib.Path(case + ".json")) for case in ids)
            MODULE.HARNESSES[name] = dataclasses.replace(MODULE.HARNESSES[name], cases=cases)

    @mock.patch.object(MODULE, "missing_app_prerequisites", return_value=[])
    @mock.patch.object(MODULE, "running_run_is_exclusive", return_value=None)
    def test_scenario_plan_and_execution_agree_and_held_cases_remain_visible(self, _exclusive, _prerequisites):
        self.set_cases()
        with mock.patch.object(MODULE, "Run") as run:
            args = ["--harnesses", "ready,not-installed", "--scenarios", "single,held"]
            with contextlib.redirect_stdout(io.StringIO()) as plan:
                self.assertEqual(0, MODULE.main([*args, "--list"]))
            run.assert_not_called()
            self.assertIn("scenario: 1 scenario(s): single", plan.getvalue())
            self.assertIn("scenario: 1 scenario(s): held", plan.getvalue())
            self.assertNotIn("multiple", plan.getvalue())
            self.assertNotIn("unused", plan.getvalue())
            self.assertNotIn("ready (some-agent): not selected", plan.getvalue())
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(2, MODULE.main(["--scenarios", "held"]))
            self.assertIn("RESULT: INCOMPLETE", out.getvalue())
            run.assert_not_called()
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(0, MODULE.main(["--scenarios", "single"]))
            run.assert_called_once()
            self.assertEqual("single", run.call_args.args[1].id)
            self.assertNotIn("RESULT not-installed", out.getvalue())
            self.assertIn("RESULT: PASS", out.getvalue())


class HarnessDiscoveryTest(unittest.TestCase):
    # A harness is a module under `harness/` that exports `HARNESS`; the runner takes everything else from that.
    def module(self, name, harness=None):
        module = types.ModuleType(name)
        if harness is not None:
            module.HARNESS = harness
        return module

    def test_a_module_without_a_harness_adds_nothing_to_the_plan(self):
        found = MODULE.harnesses_from([self.module("app"), self.module("agent_process")], {})
        self.assertEqual({}, found)

    def test_two_modules_that_name_one_harness_are_refused_before_anything_runs(self):
        modules = [self.module("a", harness("ready")), self.module("b", harness("ready"))]
        with self.assertRaisesRegex(ValueError, "'ready' is the harness of both a and b"):
            MODULE.harnesses_from(modules, {})

    def test_a_scenario_that_names_no_harness_module_is_refused_before_anything_runs(self):
        with self.assertRaisesRegex(ValueError, "no module under harness/ describes: ghost"):
            MODULE.harnesses_from([self.module("a", harness("ready"))], {"ghost": []})

    def test_a_harness_takes_its_scenarios_from_the_files_that_name_it(self):
        case = ScenarioCase(id="ready-1", harness="ready", summary="s", sessions=(), steps=(), source=pathlib.Path("c.json"))
        [ready] = MODULE.harnesses_from([self.module("a", harness("ready"))], {"ready": [case]}).values()
        self.assertEqual((case,), ready.cases)
        self.assertEqual("1 scenario(s): ready-1", ready.scenario)
        self.assertIsNotNone(ready.start)

    def test_a_harness_without_a_scenario_is_listed_with_its_reason_and_starts_nothing(self):
        [bare] = MODULE.harnesses_from([self.module("a", harness("ready", scenario=False))], {}).values()
        self.assertIsNone(bare.scenario)
        self.assertIsNone(bare.start)
        self.assertEqual("no scenario is written for it yet", bare.why_it_cannot_run())


class HarnessBoundaryTest(unittest.TestCase):
    def test_a_harness_module_imports_no_other_harness_module(self):
        # A driver takes what it shares from `app.py`, `agent_process.py`, `agent_harness.py` or a mock, never from
        # another driver: a driver that reaches into another one breaks when that one is refactored.
        harness_dir = E2E / "harness"
        trees = {path.stem: ast.parse(path.read_text(encoding="utf-8"))
                 for path in sorted(harness_dir.glob("*.py")) if not path.name.startswith("_")}
        drivers = {stem for stem, tree in trees.items()
                   if any(isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name)
                          and node.targets[0].id == "HARNESS" for node in tree.body)}
        self.assertTrue(drivers, "no module under harness/ assigns HARNESS, so this check holds nothing")
        violations = []
        for stem in sorted(drivers):
            for node in ast.walk(trees[stem]):
                if isinstance(node, ast.Import):
                    imported = [alias.name for alias in node.names]
                elif isinstance(node, ast.ImportFrom) and node.module == "harness":
                    imported = [f"harness.{alias.name}" for alias in node.names]
                elif isinstance(node, ast.ImportFrom) and node.module:
                    imported = [node.module]
                else:
                    continue
                for name in imported:
                    target = name.partition(".")[2] if name.startswith("harness.") else ""
                    if target in drivers and target != stem:
                        violations.append(f"harness.{stem} imports harness.{target}")
        self.assertEqual([], violations)


if __name__ == "__main__":
    unittest.main()
