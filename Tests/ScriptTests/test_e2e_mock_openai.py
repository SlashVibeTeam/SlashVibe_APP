import json
import pathlib
import sys
import unittest
import urllib.error
import urllib.request

E2E = pathlib.Path(__file__).resolve().parents[1] / "E2E"
sys.path.insert(0, str(E2E))
from harness.mock_llm import TextReply, ToolCall  # noqa: E402
from harness.mock_openai import MockOpenAI  # noqa: E402
sys.path.pop(0)

PROMPT = "Ask me which option to pick, then tell me my choice."


def side_request() -> dict:
    """A request of the agent's own: the prompt quoted inside its instruction, and no user text that is the prompt."""
    return {"model": "mock-model", "tools": [], "input": [
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": f"Name the session {PROMPT}."}]}]}


def conversation_request(tools: list[dict], *input_items: dict) -> dict:
    """A turn of the conversation the scenario scripts: its input carries the prompt as a user text of its own."""
    return {"model": "mock-model", "tools": tools, "input": [
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "<environment_context>"}]},
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": PROMPT}]},
        *input_items]}


FUNCTION_TOOL = {"type": "function", "name": "request_user_input"}
CUSTOM_TOOL = {"type": "custom", "name": "shell"}


class MockOpenAITest(unittest.TestCase):
    # A scenario scripts one conversation. A side request of the agent's would take the first turn for itself, and the
    # scenario's tool call would never reach the agent.

    def test_shared_terminals_receive_only_the_script_and_receipts_for_their_opening_prompt(self):
        first = MockOpenAI(turns=[TextReply(text="first reply")], prompt=PROMPT).start()
        second = MockOpenAI(turns=[TextReply(text="second reply")], prompt="Second session").start()
        try:
            first.add_session(second)
            request = conversation_request([])
            request["input"][-1]["content"][0]["text"] = "Second session"
            self.assertIn("second reply", self.answer(first, request))
            self.assertEqual([], first.requests)
            self.assertEqual([request], second.requests)
            self.assertIn("first reply", self.answer(first, conversation_request([])))
        finally:
            second.stop()
            first.stop()

    def test_a_side_request_is_answered_without_taking_a_turn(self):
        turns = [ToolCall(name="request_user_input", input={"questions": []}), TextReply(text="done")]
        mock = MockOpenAI(turns=turns, prompt=PROMPT).start()
        try:
            self.assertNotIn("request_user_input", self.answer(mock, side_request()))
            self.assertIn("request_user_input", self.answer(mock, conversation_request([FUNCTION_TOOL])))
        finally:
            mock.stop()

    def test_a_function_tool_is_answered_with_a_function_call(self):
        mock = MockOpenAI(turns=[ToolCall(id="call_e2e_1", name="request_user_input", input={"questions": []})], prompt=PROMPT).start()
        try:
            item = self.output_item(self.answer(mock, conversation_request([FUNCTION_TOOL])))
        finally:
            mock.stop()
        self.assertEqual(("function_call", "call_e2e_1", "request_user_input", '{"questions": []}'),
                         (item["type"], item["call_id"], item["name"], item["arguments"]))

    def test_an_async_question_declared_in_the_input_is_not_reported_missing(self):
        question = ToolCall(name="request_user_input_async", input={"questions": [{"title": "Choose a project"}]})
        declaration = {"type": "function", "name": question.name}
        namespace = {"type": "namespace", "name": "functions", "tools": [declaration]}
        request = conversation_request([], {"type": "additional_tools", "role": "developer", "tools": [namespace]})
        mock = MockOpenAI(turns=[question], prompt=PROMPT).start()
        try:
            self.answer(mock, request)
            self.assertEqual([], mock.notes)
        finally:
            mock.stop()

    def test_the_desktop_composer_line_break_preserves_the_scenario_and_tool_namespace(self):
        call = ToolCall(name="clock.sleep", input={"duration_ms": 3000})
        namespace = {"type": "namespace", "name": "clock", "tools": [{"type": "function", "name": "sleep"}]}
        request = conversation_request([], {"type": "additional_tools", "role": "developer", "tools": [namespace]})
        request["input"][1]["content"][0]["text"] = PROMPT + "\n"
        mock = MockOpenAI(turns=[call], prompt=PROMPT).start()
        try:
            response = self.output_item(self.answer(mock, request))
            self.assertEqual(("clock", "sleep"), (response["namespace"], response["name"]))
            self.assertEqual([], mock.notes)
        finally:
            mock.stop()

    def test_a_freeform_tool_is_answered_with_its_text_as_the_input(self):
        turns = [ToolCall(id="call_e2e_2", name="shell", input="console.log('hi')")]
        mock = MockOpenAI(turns=turns, prompt=PROMPT).start()
        try:
            item = self.output_item(self.answer(mock, conversation_request([CUSTOM_TOOL])))
        finally:
            mock.stop()
        self.assertEqual(("custom_tool_call", "call_e2e_2", "shell", "console.log('hi')"),
                         (item["type"], item["call_id"], item["name"], item["input"]))

    def test_every_kind_of_tool_result_is_read_back(self):
        mock = MockOpenAI(turns=[TextReply(text="done")], prompt=PROMPT).start()
        try:
            results = [{"type": "function_call_output", "call_id": "call_e2e_1", "output": "Alpha"},
                       {"type": "custom_tool_call_output", "call_id": "call_e2e_2", "output": "Chunk ID: 72\n"}]
            self.answer(mock, conversation_request([FUNCTION_TOOL, CUSTOM_TOOL], *results))
        finally:
            self.assertEqual(["Alpha", "Chunk ID: 72\n"], mock.tool_results())
            mock.stop()

    def test_a_request_outside_the_protocol_is_refused_and_noted(self):
        mock = MockOpenAI(prompt=PROMPT).start()
        try:
            with self.assertRaises(urllib.error.HTTPError) as refused:
                urllib.request.urlopen(mock.base_url + "/v1/models", timeout=10)
            self.assertEqual(404, refused.exception.code)
            self.assertTrue(any("/v1/models" in note for note in mock.notes), mock.notes)
        finally:
            mock.stop()

    def answer(self, mock: MockOpenAI, body: dict) -> str:
        request = urllib.request.Request(
            mock.base_url + "/v1/responses", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=10) as response:
            return response.read().decode()

    def output_item(self, event_stream: str) -> dict:
        """The output item of the `response.output_item.done` event: what the agent reads its tool call from."""
        frames = [json.loads(line[len("data: "):]) for line in event_stream.splitlines() if line.startswith("data: ")]
        return next(frame["item"] for frame in frames if frame["type"] == "response.output_item.done")


if __name__ == "__main__":
    unittest.main()
