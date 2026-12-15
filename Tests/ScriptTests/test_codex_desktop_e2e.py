"""Codex Desktop E2E must prove the answer without consulting any user sessions."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1] / "E2E"
sys.path.insert(0, str(ROOT))
from harness import codex_desktop, codex_waiting  # noqa: E402
from harness.codex_answer import Question, TOOL, OPEN, CLOSE  # noqa: E402
from harness.mock_llm import ToolCall  # noqa: E402
from scenarios.loader import load_scenario  # noqa: E402
sys.path.pop(0)

PROMPT = "test prompt"
OPTIONS = ["A. Time", "B. Battery", "C. Network"]
EXPECTED = [OPTIONS[0], OPTIONS[2]]
CALL = ToolCall(TOOL, {"questions": [{"title": "可多选", "options": OPTIONS}]}, "call_1")


def output(value, call=CALL.id):
    return {"type": "function_call_output", "call_id": call, "output": json.dumps(value)}


def message(text):
    return {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}


def response(answer, call=CALL.id, index=0):
    return {"questionItemId": json.dumps([TOOL, call, index]), "answer": answer}


def steer(answer):
    return message(OPEN + "\n" + json.dumps([response(answer)]) + "\n" + CLOSE)


ACK = output({"accepted": True})


class DesktopAnswerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.sandbox = Path(temp.name)
        directory = self.sandbox / ".codex/sessions"
        directory.mkdir(parents=True)
        self.path = directory / "rollout-test.jsonl"
        self.event("item_completed", thread_id="thread", turn_id="turn", item={
            "id": CALL.id, "type": "AgentMessage", "delivery": "async", **CALL.input})
        self.question = Question.find(self.sandbox, CALL)
        self.assertIsNotNone(self.question)

    def event(self, kind, **fields):
        with self.path.open("a") as file:
            file.write(json.dumps({"type": "event_msg", "payload": {"type": kind, **fields}}) + "\n")

    def verify(self, entries, *, expected=EXPECTED, sent=None, prompt=PROMPT):
        request = {"input": [message(prompt), *(entries if sent is None else sent)]}
        return self.question.verify([request], PROMPT, entries, expected)

    def test_acceptance_and_the_labels_in_the_prompt_cannot_pass_as_answers(self):
        entries = [ACK, message(" ".join(EXPECTED))]
        with self.assertRaises(ValueError):
            self.verify(entries)
        self.assertIn("no answer", self.verify([ACK], expected=[]))
        with self.assertRaises(ValueError):
            self.verify([ACK, steer(" ".join(EXPECTED))], expected=[])

    def test_steering_with_the_original_identity_accepts_only_the_selection(self):
        self.verify([ACK, steer(" ".join(reversed(EXPECTED)))])
        self.verify([ACK, steer(OPTIONS[1])], expected=[OPTIONS[1]])

    def test_tool_answer_must_have_one_exact_question_and_no_extra_choice(self):
        self.verify([output(response(EXPECTED))])
        for entry in (output(response(OPTIONS)), output(response(EXPECTED, index=1)),
                      output(response(EXPECTED, call="other")), output(response(EXPECTED), call="other"),
                      output(response([OPTIONS[0]] * 2))):
            with self.subTest(entry=entry), self.assertRaises(ValueError):
                self.verify([entry])

    def test_duplicate_delivery_and_disagreement_between_model_and_rollout_fail(self):
        good = output(response(EXPECTED))
        for entries, sent in (([good, good], [good]), ([good], [good, good]), ([ACK], [good]), ([good], [ACK])):
            with self.subTest(entries=entries, sent=sent), self.assertRaises(ValueError):
                self.verify(entries, sent=sent)
        with self.assertRaises(ValueError):
            self.verify([good], prompt="a side request")

    def test_result_after_the_issuing_turn_does_not_count(self):
        self.event("task_complete", turn_id="turn")
        with self.path.open("a") as file:
            file.write(json.dumps({"type": "response_item", "payload": output(response(EXPECTED))}) + "\n")
        self.assertEqual([], self.question.completed_items())

    def test_schema_drift_on_a_complete_row_names_the_bad_record(self):
        with self.path.open("ab") as file:
            file.write(b'{"type":"event_msg","payload":{"type":"item_completed"}}\n')
        with self.assertRaisesRegex(ValueError, "rollout-test.jsonl:2"):
            self.question.completed_items()

    def test_partial_utf8_in_an_unfinished_row_waits_for_the_next_poll(self):
        with self.path.open("ab") as file:
            file.write('{"note":"选'.encode("utf-8")[:-1])
        self.assertIsNone(self.question.completed_items())

    def test_hook_delivery_cannot_be_proven_by_an_ipc_steer_or_a_second_follow_up(self):
        for entries in ([ACK, steer(" ".join(EXPECTED))], [output(response(EXPECTED))]):
            request = {"input": [message(PROMPT), *entries]}
            with self.assertRaises(ValueError):
                requests = [request] if len(entries) == 2 else [request, request]
                self.question.verify(requests, PROMPT, entries, EXPECTED, via_hook=True)

    def test_hook_outcome_and_elapsed_time_belong_to_the_issuing_turn_and_call(self):
        path = self.sandbox / "events"
        def check(duration, *, turn="turn", call=CALL.id, status="completed", answered=False, limits=None):
            run = {"eventName": "postToolUse", "id": "test:" + call, "status": status, "durationMs": duration}
            event = {"method": "hook/completed", "params": {"threadId": "thread", "turnId": turn, "run": run}}
            path.write_text(json.dumps(event) + "\n")
            return self.question.verify_post_tool(path, answered=answered, duration_ms=limits)

        self.assertIn("30008 ms", check(30008, limits=[28500, 35000]))
        self.assertIn("68 ms", check(68, limits=[0, 2500]))
        self.assertIn("stopped", check(7000, status="stopped", answered=True))
        for change in (dict(limits=[28500, 35000]), dict(turn="stale"), dict(call="different"),
                       dict(status="stopped"), dict(answered=True)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                check(68, **change)

    def test_a_steer_from_another_turn_cannot_close_this_question(self):
        entry = steer(" ".join(EXPECTED))
        entry["internal_chat_message_metadata_passthrough"] = {"turn_id": "another-turn"}
        with self.path.open("a") as file:
            file.write(json.dumps({"type": "response_item", "payload": entry}) + "\n")
        self.event("task_complete", turn_id="turn")
        with self.assertRaisesRegex(ValueError, "different turn"):
            self.question.completed_items()

    def test_aborted_turn_is_not_a_completed_turn(self):
        self.event("turn_aborted", turn_id="turn")
        with self.assertRaises(ValueError):
            self.question.completed_items()


class DesktopLaunchTest(unittest.TestCase):
    def test_real_desktop_is_opt_in_and_never_attaches_to_an_open_user_window(self):
        with patch.dict(os.environ, {codex_desktop.OPT_IN: ""}):
            self.assertIn(codex_desktop.OPT_IN, codex_desktop.held_reason())
        with patch.dict(os.environ, {codex_desktop.OPT_IN: "1"}), patch.object(Path, "is_file", return_value=True), \
                patch("subprocess.check_output", return_value="/Applications/ChatGPT.app/Contents/MacOS/ChatGPT\n"):
            self.assertIn("already running", codex_desktop.held_reason())

    def test_no_credentials_or_real_codex_home_reach_the_test_process(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as temp:
            home = Path(temp).resolve()
            codex_waiting.prepare(home)
            command, env = codex_waiting.host_launch(home, ["x"], {"OPENAI_API_KEY": "x", "CODEX_HOME": "y"})
            self.assertNotIn("OPENAI_API_KEY", env)
            self.assertNotIn("CODEX_HOME", env)
            self.assertEqual(home, Path(env["HOME"]).resolve())
            self.assertEqual("/usr/bin/sandbox-exec", command[0])

    def test_bundled_backend_replays_the_gui_cases_and_checks_both_unanswered_deadlines(self):
        cases = {case.id: case for case in (load_scenario(p) for p in
                (ROOT / "scenarios/agent_monitor/codex_desktop").glob("*.json"))}
        for shape in ("single", "multi"):
            gui = cases[f"codex-desktop-choice-{shape}"]
            backend = cases[f"codex-desktop-server-choice-{shape}"]
            self.assertEqual(gui.harness, "codex-desktop")
            self.assertEqual(backend.harness, "codex-desktop-server")
            self.assertEqual(gui.sessions, backend.sessions)
            self.assertEqual(gui.steps, backend.steps)
            checks = [step for step in gui.steps if step["action"] == "assert_agent_reply"]
            self.assertEqual(len(checks), 1)
            self.assertTrue(checks[0]["answers"])
            self.assertNotIn("acceptance_only", checks[0])
        for which, bounds in (("no-ipc", [28500, 35000]), ("no-screen", [0, 2500])):
            case = cases[f"codex-desktop-server-{which}"]
            self.assertEqual(case.harness, "codex-desktop-server")
            self.assertEqual(case.simulator, which != "no-screen")
            checks = [step for step in case.steps if step["action"] == "assert_agent_reply"]
            self.assertEqual(len(checks), 1)
            self.assertTrue(checks[0]["acceptance_only"])
            self.assertEqual(checks[0]["hook_duration_ms"], bounds)


if __name__ == "__main__":
    unittest.main()
