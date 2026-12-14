#!/usr/bin/env python3
"""Mock of an OpenAI-compatible Chat Completions API (`POST /v1/chat/completions`, SSE) for E2E runs.

One server serves an entire sandbox (OpenCode sessions in the same home share one background service and one provider
config). Each scripted session registers its prompt and turns and receives a view exposing `.requests`, `.notes`, and
`.tool_results()` matching `MockAnthropic`. Side requests without tools (such as session naming) are answered outside
any script.
"""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Sequence

from harness.mock_llm import TextReply, ToolCall, Turn, TurnScript

NOT_IN_SCENARIO = TextReply(text="E2E Session")


def _first_user_text(body: dict) -> str:
    for message in body.get("messages") or []:
        if message.get("role") != "user":
            continue
        content = message.get("content")
        if isinstance(content, str):
            return content
        if isinstance(content, list):
            return "".join(
                part.get("text", "") for part in content if isinstance(part, dict)
            )
    return ""


def _tool_results(body: dict) -> list[str]:
    found: list[str] = []
    for message in body.get("messages") or []:
        if message.get("role") != "tool":
            continue
        content = message.get("content")
        found.append(content if isinstance(content, str) else json.dumps(content))
    return found


def _offered_tools(body: dict) -> list[str]:
    names: list[str] = []
    for tool in body.get("tools") or []:
        if not isinstance(tool, dict):
            continue
        fn = tool.get("function")
        name = fn.get("name") if isinstance(fn, dict) else tool.get("name")
        if isinstance(name, str) and name:
            names.append(name)
    return names


def _send_turn(wfile, model: str, turn: Turn, index: int) -> None:
    completion_id = f"chatcmpl_e2e_{index}"
    if isinstance(turn, ToolCall):
        chunks = [
            {
                "id": completion_id,
                "object": "chat.completion.chunk",
                "created": 1700000000 + index,
                "model": model,
                "choices": [{
                    "index": 0,
                    "delta": {
                        "role": "assistant",
                        "content": None,
                        "tool_calls": [{
                            "index": 0,
                            "id": turn.id,
                            "type": "function",
                            "function": {
                                "name": turn.name,
                                "arguments": json.dumps(turn.input),
                            },
                        }],
                    },
                    "finish_reason": None,
                }],
            },
            {
                "id": completion_id,
                "object": "chat.completion.chunk",
                "created": 1700000000 + index,
                "model": model,
                "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                "usage": {"prompt_tokens": 25, "completion_tokens": 15, "total_tokens": 40},
            },
        ]
    else:
        chunks = [
            {
                "id": completion_id,
                "object": "chat.completion.chunk",
                "created": 1700000000 + index,
                "model": model,
                "choices": [{
                    "index": 0,
                    "delta": {"role": "assistant", "content": turn.text},
                    "finish_reason": None,
                }],
            },
            {
                "id": completion_id,
                "object": "chat.completion.chunk",
                "created": 1700000000 + index,
                "model": model,
                "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 25, "completion_tokens": 15, "total_tokens": 40},
            },
        ]
    for chunk in chunks:
        wfile.write(f"data: {json.dumps(chunk)}\n\n".encode("utf-8"))
        wfile.flush()
    wfile.write(b"data: [DONE]\n\n")
    wfile.flush()


class _RegisteredScript:
    def __init__(self, prompt: str, turns: Sequence[Turn]) -> None:
        self.prompt = prompt
        self.script = TurnScript(turns)
        self.requests: list[dict] = []


class MockOpenAICompatibleSession:
    """Session-scoped view over a shared `MockOpenAICompatible` server."""

    def __init__(self, server: "MockOpenAICompatible", entry: _RegisteredScript) -> None:
        self._server = server
        self._entry = entry

    @property
    def requests(self) -> list[dict]:
        return self._server.session_requests(self._entry)

    @property
    def notes(self) -> list[str]:
        return self._server.session_notes(self._entry)

    def tool_results(self) -> list[str]:
        with self._server._lock:
            return [content for body in self._entry.requests for content in _tool_results(body)]

    def stop(self) -> None:
        # Shared server lifecycle is owned by the sandbox cleanup hook.
        pass


class MockOpenAICompatible:
    """Local HTTP server speaking OpenAI Chat Completions SSE and routing requests by session prompt."""

    def __init__(self, port: int = 0) -> None:
        self._entries: list[_RegisteredScript] = []
        self.requests: list[dict] = []
        self._lock = threading.Lock()
        self._stopped = False
        mock = self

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
                    mock.requests.append(body)
                    offered = _offered_tools(body)
                    entry = mock._match(body, offered)
                    if entry is not None:
                        entry.requests.append(body)
                        turn = entry.script.next_turn(offered)
                    else:
                        turn = NOT_IN_SCENARIO
                    turn_index = len(mock.requests)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                _send_turn(self.wfile, body.get("model", "scripted"), turn, turn_index)

        self._server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    def _match(self, body: dict, offered: list[str]) -> _RegisteredScript | None:
        # Side requests (such as session naming) carry no tools and must not consume a scripted turn.
        if not offered:
            return None
        first_user = _first_user_text(body)
        stripped = first_user.strip()
        for entry in self._entries:
            if stripped == entry.prompt.strip():
                return entry
        # OpenCode prefixes subagent prompts (e.g. "You are a subagent spawned by another session.\n").
        for entry in self._entries:
            if entry.prompt in first_user:
                return entry
        return None

    def register(self, prompt: str, turns: Sequence[Turn]) -> MockOpenAICompatibleSession:
        entry = _RegisteredScript(prompt, turns)
        with self._lock:
            self._entries.append(entry)
        return MockOpenAICompatibleSession(self, entry)

    def session_requests(self, entry: _RegisteredScript) -> list[dict]:
        with self._lock:
            return list(entry.requests)

    def session_notes(self, entry: _RegisteredScript) -> list[str]:
        with self._lock:
            return list(entry.script.notes)

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self._server.server_address[1]}/v1"

    def start(self) -> "MockOpenAICompatible":
        self._thread.start()
        return self

    def stop(self) -> None:
        with self._lock:
            if self._stopped:
                return
            self._stopped = True
        self._server.shutdown()
        self._server.server_close()
