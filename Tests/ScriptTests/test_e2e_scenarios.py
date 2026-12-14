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


if __name__ == "__main__":
    unittest.main()
