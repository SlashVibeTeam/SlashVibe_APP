import json
import pathlib
import sys
import tempfile
import unittest

E2E = pathlib.Path(__file__).resolve().parents[1] / "E2E"
sys.path.insert(0, str(E2E))
from scenarios.loader import load_scenario  # noqa: E402
sys.path.pop(0)


def refusal(body: dict) -> str:
    """What the loader says about a scenario it refuses."""
    with tempfile.TemporaryDirectory() as directory:
        path = pathlib.Path(directory) / "case.json"
        path.write_text(json.dumps(body), encoding="utf-8")
        try:
            load_scenario(path)
        except ValueError as error:
            return str(error)
    raise AssertionError("the loader took the scenario without a word")


class ScenarioFieldTest(unittest.TestCase):
    def test_a_field_nothing_reads_is_refused_rather_than_dropped(self):
        # The same key at a place the loader does not read would leave the session in the default mode, and the run
        # would fail at the model, where the reason cannot be seen.
        message = refusal({"id": "x", "harness": "h", "summary": "s", "prompt": "p",
                           "turns": [{"type": "text", "text": "t"}], "steps": [],
                           "permission_mode": "manual", "collabration_mode": "plan"})
        self.assertIn("collabration_mode, which nothing reads", message)

    def test_the_offline_case_cannot_accidentally_enable_the_simulator_with_a_string(self):
        message = refusal({"id": "x", "harness": "h", "summary": "s", "prompt": "p",
                           "turns": [{"type": "text", "text": "t"}], "steps": [], "simulated_screen": "false"})
        self.assertIn("simulated_screen must be a boolean", message)

    def test_a_scenario_with_sessions_names_the_session_fields_on_each_session(self):
        message = refusal({"id": "x", "harness": "h", "summary": "s", "mode": "plan",
                           "sessions": [{"name": "a", "prompt": "p", "turns": [{"type": "text", "text": "t"}]}],
                           "steps": []})
        self.assertIn("the scenario has mode, which nothing reads", message)

    def test_a_session_of_a_scenario_with_sessions_is_held_to_the_session_fields(self):
        message = refusal({"id": "x", "harness": "h", "summary": "s",
                           "sessions": [{"name": "a", "prompt": "p", "turns": [{"type": "text", "text": "t"}],
                                         "steps": []}],
                           "steps": []})
        self.assertIn("session 1 has steps, which nothing reads", message)

    def test_files_sub_scripts_and_mode_are_read_rather_than_refused(self):
        # `files` is the scenario's, `mode` and `sub_scripts` a session's: a field the loader reads that is left off
        # these lists refuses every scenario that names it.
        for with_sessions in (False, True):
            with self.subTest(with_sessions=with_sessions), tempfile.TemporaryDirectory() as directory:
                session = {"prompt": "p", "mode": "plan", "turns": [{"type": "text", "text": "t"}],
                           "sub_scripts": [{"prompt": "sub", "turns": [{"type": "text", "text": "u"}]}]}
                body = {"id": "x", "harness": "h", "summary": "s", "steps": [], "files": {"note.txt": "hello"},
                        **({"sessions": [session]} if with_sessions else session)}
                path = pathlib.Path(directory) / "case.json"
                path.write_text(json.dumps(body), encoding="utf-8")

                case = load_scenario(path)

                self.assertEqual(case.files, (("note.txt", "hello"),))
                self.assertEqual(case.sessions[0].mode, "plan")
                self.assertEqual([prompt for prompt, _ in case.sessions[0].sub_scripts], ["sub"])


if __name__ == "__main__":
    unittest.main()
