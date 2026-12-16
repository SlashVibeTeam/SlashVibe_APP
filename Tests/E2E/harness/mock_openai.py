#!/usr/bin/env python3
"""Mock of the OpenAI Responses API (`POST <base>/responses`, SSE) for E2E runs.

Each instance serves a scripted sequence of `Turn`s (`ToolCall` or `TextReply`) and records every request body
in order so scenarios can assert what the real agent sent back. Only the conversation the scenario scripts — the one
with a user text that is the scenario's prompt — is served from the script; the agent's own side requests are answered
without touching it.

A tool call is sent in the shape the agent declared for that tool in the request's tool list: a `function` tool gets a
`function_call` output item, and a tool of any other kind gets a `custom_tool_call` whose input is the turn's input text.
A tool missing from the list is a remark for a failing run, never a skipped turn (`TurnScript`).

Standalone, for a manual look:  python3 Tests/E2E/harness/mock_openai.py [port]
"""

from __future__ import annotations

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Sequence

from harness.mock_llm import TextReply, ToolCall, Turn, TurnScript

DEFAULT_PROMPT = "Ask me which option to pick, then tell me my choice."
NOT_IN_SCENARIO = TextReply(text="(a request outside the scenario)")
DEFAULT_TURNS: tuple[Turn, ...] = (TextReply(text="The mock has no conversation scripted."),)
TOOL_RESULT_TYPES = ("function_call_output", "custom_tool_call_output")


def user_texts(body: dict) -> list[str]:
    """The text of every user message in the request's input, one entry a part of its own."""
    texts = []
    for item in body.get("input") or []:
        if not isinstance(item, dict) or item.get("role") != "user" or item.get("type", "message") != "message":
            continue
        content = item.get("content")
        if isinstance(content, str):
            texts.append(content)
            continue
        texts += [str(part.get("text")) for part in content or [] if isinstance(part, dict) and part.get("text") is not None]
    return texts


def opens_the_conversation(body: dict, prompt: str) -> bool:
    """Whether a request continues the conversation the scenario scripts: its input holds the scenario's prompt as a
    user text of its own. Everything else is the agent's own side request — it may quote the prompt inside an
    instruction of its own — and must not take a turn from the script."""
    # The desktop composer appends a line break. A title-generation request quotes the
    # same prompt inside an instruction and must still leave the script untouched.
    return any(text == prompt or text == prompt + "\n" for text in user_texts(body))


def tool_results(body: dict) -> list[str]:
    """The output of every tool result in what the agent sent back, in order."""
    found = []
    for item in body.get("input") or []:
        if isinstance(item, dict) and item.get("type") in TOOL_RESULT_TYPES:
            output = item.get("output")
            found.append(output if isinstance(output, str) else json.dumps(output))
    return found


def tool_kinds(body: dict) -> dict[str, str]:
    """The wire kind the agent declared for each tool it offered: `function`, `custom`, a local shell, or whatever else
    the current version sends. A tool inside a namespace is listed under its own name and under `namespace.name`."""
    kinds: dict[str, str] = {}
    # Codex also declares tools in developer input items, including async questions in the functions namespace.
    tools = list(body.get("tools") or [])
    for item in body.get("input") or []:
        if isinstance(item, dict) and item.get("type") == "additional_tools":
            tools.extend(item.get("tools") or [])
    for tool in tools:
        if not isinstance(tool, dict) or tool.get("name") is None:
            continue
        if tool.get("type") == "namespace":
            for inner in tool.get("tools") or []:
                if isinstance(inner, dict) and inner.get("name"):
                    kinds[str(inner["name"])] = str(inner.get("type"))
                    kinds[f"{tool['name']}.{inner['name']}"] = str(inner.get("type"))
        else:
            kinds[str(tool["name"])] = str(tool.get("type"))
    return kinds


class _Stream:
    """The server-sent events of one response, in the order the Responses API sends them."""

    def __init__(self, wfile, model: str, response_id: str, kinds: dict[str, str]) -> None:
        self._wfile = wfile
        self._model = model
        self._response_id = response_id
        self._created_at = int(time.time())
        self._kinds = kinds
        self._sequence = 0
        self.output: list[dict] = []

    def emit(self, event: str, data: dict) -> None:
        frame = {"type": event, "sequence_number": self._sequence, **data}
        self._wfile.write(f"event: {event}\ndata: {json.dumps(frame)}\n\n".encode())
        self._wfile.flush()
        self._sequence += 1

    def _response(self, status: str) -> dict:
        return {
            "id": self._response_id, "object": "response", "created_at": self._created_at,
            "status": status, "model": self._model, "output": self.output,
            "usage": {"input_tokens": 25, "input_tokens_details": {"cached_tokens": 0},
                      "output_tokens": 40, "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 65},
        }

    def added(self, item: dict) -> None:
        self.emit("response.output_item.added", {"output_index": 0, "item": item})

    def done(self, item: dict) -> None:
        self.output.append(item)
        self.emit("response.output_item.done", {"output_index": 0, "item": item})

    def delta(self, event: str, item_id: str, delta: str, **fields) -> None:
        self.emit(event, {"item_id": item_id, "output_index": 0, "delta": delta, **fields})

    def send_turn(self, turn: Turn, index: int) -> None:
        self.emit("response.created", {"response": self._response("in_progress")})
        if isinstance(turn, ToolCall):
            self._tool_call(turn, f"item_e2e_{index}")
        else:
            self._text(turn, f"msg_e2e_{index}")
        self.emit("response.completed", {"response": self._response("completed")})

    def _tool_call(self, turn: ToolCall, item_id: str) -> None:
        """A function tool takes its arguments as JSON text; a freeform tool takes its input as it is."""
        text = turn.input if isinstance(turn.input, str) else json.dumps(turn.input)
        item = {"id": item_id, "call_id": turn.id, "name": turn.name}
        namespace, _, name = turn.name.rpartition(".")
        if namespace and turn.name in self._kinds and name in self._kinds:
            item.update(namespace=namespace, name=name)
        if self._kinds.get(turn.name, "function") == "function":
            item.update(type="function_call", arguments="")
            self.added({**item, "status": "in_progress"})
            self.delta("response.function_call_arguments.delta", item_id, text)
            self.emit("response.function_call_arguments.done", {"item_id": item_id, "output_index": 0, "arguments": text})
            self.done({**item, "arguments": text, "status": "completed"})
        else:
            item.update(type="custom_tool_call", input="")
            self.added({**item, "status": "in_progress"})
            self.delta("response.custom_tool_call_input.delta", item_id, text)
            self.emit("response.custom_tool_call_input.done", {"item_id": item_id, "output_index": 0, "input": text})
            self.done({**item, "input": text, "status": "completed"})

    def _text(self, turn: TextReply, item_id: str) -> None:
        part = {"type": "output_text", "text": turn.text, "annotations": []}
        message = {"type": "message", "id": item_id, "role": "assistant"}
        self.added({**message, "content": [], "status": "in_progress"})
        self.emit("response.content_part.added",
                  {"item_id": item_id, "output_index": 0, "content_index": 0, "part": {**part, "text": ""}})
        self.delta("response.output_text.delta", item_id, turn.text, content_index=0)
        self.emit("response.output_text.done", {"item_id": item_id, "output_index": 0, "content_index": 0, "text": turn.text})
        self.emit("response.content_part.done", {"item_id": item_id, "output_index": 0, "content_index": 0, "part": part})
        self.done({**message, "content": [part], "status": "completed"})


class MockOpenAI:
    """Local HTTP server speaking the OpenAI Responses SSE and recording every request."""

    def __init__(self, turns: Sequence[Turn] = DEFAULT_TURNS, port: int = 0, prompt: str = DEFAULT_PROMPT) -> None:
        self._script = TurnScript(turns)
        self._prompt = prompt
        self.requests: list[dict] = []
        self._lock = threading.Lock()
        mock = self
        self._sessions: list[MockOpenAI] = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                try:
                    body = json.loads(self.rfile.read(length) or b"{}")
                except ValueError:
                    self.send_error(400, "body is not JSON")
                    return
                with mock._lock:
                    target = next((peer for peer in mock._sessions if opens_the_conversation(body, peer._prompt)), mock)
                with target._lock:
                    target.requests.append(body)
                    kinds = tool_kinds(body)
                    scripted = opens_the_conversation(body, target._prompt)
                    turn = target._script.next_turn(sorted(kinds)) if scripted else NOT_IN_SCENARIO
                    turn_index = len(target.requests)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                _Stream(self.wfile, body.get("model", "mock-model"), f"resp_e2e_{turn_index}", kinds).send_turn(turn, turn_index)

            def do_GET(self) -> None:
                with mock._lock:
                    mock._script.note(f"{self.command} {self.path} was answered with 404: the mock speaks POST only")
                self.send_error(404)

        self._server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self._server.server_address[1]}"

    @property
    def notes(self) -> list[str]:
        """What a failing run should know about the requests served so far."""
        with self._lock:
            return list(self._script.notes)

    def add_session(self, peer: "MockOpenAI") -> None:
        """Dispatch a shared terminal's requests to its own script and request log."""
        with self._lock:
            if peer._prompt == self._prompt or any(peer._prompt == item._prompt for item in self._sessions):
                raise ValueError("shared sessions need distinct opening prompts")
            self._sessions.append(peer)

    def start(self) -> "MockOpenAI":
        self._thread.start()
        return self

    def stop(self) -> None:
        self._server.shutdown()
        self._server.server_close()

    def tool_results(self) -> list[str]:
        """The output of every tool result the agent sent back so far, in order."""
        with self._lock:
            return [output for body in self.requests for output in tool_results(body)]


def main(argv: list[str]) -> int:
    mock = MockOpenAI(port=int(argv[0]) if argv else 0).start()
    print(f"mock OpenAI Responses API on {mock.base_url}  (Ctrl-C to stop)", flush=True)
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        mock.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
