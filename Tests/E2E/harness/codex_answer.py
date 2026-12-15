"""Evidence for one Codex async question, independent of how the desktop agent started."""

from __future__ import annotations

import json
from itertools import permutations
from dataclasses import dataclass
from pathlib import Path

from harness.mock_llm import ToolCall
from harness.mock_openai import opens_the_conversation, user_texts

TOOL = "request_user_input_async"
OPEN = "<send_user_message_question_reply>"
CLOSE = "</send_user_message_question_reply>"


def records(path: Path):
    # The writer may still be appending the last record.
    with path.open("rb") as stream:
        for number, line in enumerate(stream, 1):
            if not line.endswith(b"\n"):
                continue
            row = json.loads(line)
            if not isinstance(row, dict) or "type" not in row or not isinstance(row.get("payload"), dict):
                raise ValueError(f"Unexpected Codex record at {path.name}:{number}")
            event = row["payload"]
            if event.get("type") == "item_completed" and not isinstance(event.get("item"), dict):
                raise ValueError(f"Missing Codex item at {path.name}:{number}")
            yield row


@dataclass(frozen=True)
class Question:
    path: Path
    thread: str
    turn: str
    call: ToolCall

    @classmethod
    def find(cls, sandbox: Path, call: ToolCall) -> Question | None:
        for path in (sandbox / ".codex/sessions").rglob("*.jsonl"):
            for row in records(path):
                event = row["payload"]
                if row["type"] != "event_msg" or event.get("type") != "item_completed":
                    continue
                item = event["item"]
                if item.get("id") != call.id:
                    continue
                if (item.get("type") != "AgentMessage" or item.get("delivery") != "async"
                        or item.get("questions") != call.input["questions"]):
                    raise ValueError("Codex did not publish the scripted choices as an async AgentMessage")
                if not event.get("thread_id") or not event.get("turn_id"):
                    raise ValueError("Codex supplied no thread or turn identity")
                return cls(path, event["thread_id"], event["turn_id"], call)
        return None

    def completed_items(self) -> list[dict] | None:
        """Only the issuing turn may satisfy the assertion. A later chat message cannot."""
        items = []
        started = False
        for row in records(self.path):
            event = row["payload"]
            if row["type"] == "event_msg":
                if event.get("type") == "item_completed" and event["item"].get("id") == self.call.id:
                    started = event.get("thread_id") == self.thread and event.get("turn_id") == self.turn
                if not started:
                    continue
                if event.get("type") in ("turn_aborted", "task_started"):
                    raise ValueError("issuing turn was interrupted or replaced")
                if event.get("type") == "task_complete" and event.get("turn_id") == self.turn:
                    if event.get("error") is not None:
                        raise ValueError("Codex ended the issuing turn with an error")
                    return items
            elif started and row["type"] == "response_item":
                metadata = event.get("internal_chat_message_metadata_passthrough")
                if metadata is not None and not isinstance(metadata, dict):
                    raise ValueError("Unexpected Codex turn metadata")
                owner = (metadata or {}).get("turn_id")
                if owner is not None and owner != self.turn:
                    if event.get("call_id") == self.call.id or event.get("role") == "user":
                        raise ValueError("Codex returned the result on a different turn")
                    continue
                items.append(event)
        return None

    def verify_post_tool(self, path: Path, *, answered: bool, duration_ms: list[int] | None) -> str:
        """The stdio driver records Codex's own timing, including when nobody presses a key."""
        runs = []
        with path.open() as events:
            for line in events:
                event = json.loads(line)
                if event.get("method") != "hook/completed":
                    continue
                params = event["params"]
                run = params["run"]
                if (params["threadId"] == self.thread and params["turnId"] == self.turn
                        and run["eventName"] == "postToolUse" and run["id"].endswith(":" + self.call.id)):
                    runs.append(run)
        if len(runs) != 1:
            raise ValueError(f"Expected one PostToolUse for {self.call.id}, saw {len(runs)}")
        run = runs[0]
        # continue=false replaces the tool result. Declining to answer must preserve it.
        if run["status"] != ("stopped" if answered else "completed"):
            raise ValueError(f"Unexpected PostToolUse status {run['status']}")
        elapsed = run.get("durationMs")
        if type(elapsed) is not int or elapsed < 0:
            raise ValueError("Missing PostToolUse duration")
        if duration_ms is not None:
            if (not isinstance(duration_ms, list) or len(duration_ms) != 2
                    or any(type(n) is not int for n in duration_ms)
                    or not 0 <= duration_ms[0] <= elapsed < duration_ms[1]):
                raise ValueError(f"PostToolUse took {elapsed} ms, expected {duration_ms} ms")
        return f"PostToolUse {run['status']} after {elapsed} ms"

    def verify(self, requests: list[dict], prompt: str, items: list[dict], expected: list[str],
               *, via_hook: bool = False) -> str:
        """Check both the agent's record and the model's input. Never search the question text."""
        following = [body["input"] for body in requests if opens_the_conversation(body, prompt)
                     and tool_outputs(body, self.call.id)]
        if not following:
            raise ValueError("no follow-up model request for the original tool call")
        if via_hook and len(following) != 1:
            raise ValueError(f"Expected one model follow-up after PostToolUse, saw {len(following)}")
        # Native IPC steering may carry the full earlier history on subsequent requests.
        for name, entries in [("rollout", items), ("model", following[-1])]:
            outputs = tool_outputs({"input": entries}, self.call.id)
            if len(outputs) != 1:
                raise ValueError(f"{name}: expected one tool result for {self.call.id}, saw {len(outputs)}")
            output = outputs[0]
            if isinstance(output, str):
                output = json.loads(output)
            replies = []
            if not (isinstance(output, dict) and set(output) == {"accepted"} and output["accepted"] is True):
                replies.append(output)
            for text in user_texts({"input": entries}):
                if text.startswith(OPEN) and text.endswith(CLOSE):
                    if via_hook:
                        raise ValueError(f"{name}: unexpected steering message on a hook-only run")
                    envelope = json.loads(text[len(OPEN):-len(CLOSE)])
                    replies.extend(envelope if isinstance(envelope, list) else [envelope])
            if not expected and not replies:
                continue
            if not expected or len(replies) != 1 or not isinstance(replies[0], dict):
                raise ValueError(f"{name}: expected {'one answer' if expected else 'no answer'}, saw {len(replies)}")
            reply = replies[0]
            key = reply.get("questionItemId")
            identity = json.loads(key) if isinstance(key, str) else None
            title = self.call.input["questions"][0]["title"]
            if (identity != [TOOL, self.call.id, 0] or type(identity[2]) is not int
                    or reply.get("question", title) != title):
                raise ValueError(f"{name}: reply belongs to a different question")
            answer = reply.get("answer")
            if not matches_selection(answer, expected):
                raise ValueError(f"{name}: expected exactly {expected!r}, got {answer!r}")
        result = f"answers {expected!r}" if expected else "acceptance only, no answer"
        return f"original turn {self.turn}, rollout and model agree: {result}"


def matches_selection(answer: object, expected: list[str]) -> bool:
    # Codex steering serializes a set as space-separated labels. The label order can vary.
    if isinstance(answer, list):
        return all(isinstance(label, str) for label in answer) and sorted(answer) == sorted(expected)
    # The screen supports at most six choices, so the comparison is bounded.
    return (isinstance(answer, str) and 1 <= len(expected) <= 6
            and any(answer == " ".join(order) for order in permutations(expected)))


def tool_outputs(body: dict, call_id: str) -> list:
    return [item.get("output") for item in body.get("input") or [] if isinstance(item, dict)
            and item.get("type") == "function_call_output" and item.get("call_id") == call_id]
