"""Check both the model request and the real CLI rollout for asynchronous questions."""

import json
from pathlib import Path

from harness.mock_openai import MockOpenAI, user_texts

PREFIX = "<send_user_message_question_reply>"
SUFFIX = "</send_user_message_question_reply>"


def _events(path: Path) -> list[dict]:
    # The agent may still be appending the last line when we poll.
    return [json.loads(line)["payload"] for line in path.read_text().splitlines() if line.endswith("}")]


def model_replies(mock: MockOpenAI) -> list[str]:
    return [text for body in mock.requests for text in user_texts(body) if text.startswith(PREFIX)]


def delivered(sandbox: Path, transcripts: str, mock: MockOpenAI, step: dict) -> bool:
    expected = ["request_user_input_async", step["call"], 0]

    def matches(text: str | None) -> bool:
        if not text or not text.startswith(PREFIX) or not text.endswith(SUFFIX):
            return False
        return any(json.loads(reply["questionItemId"]) == expected
                   and reply["question"] == step["question"] and reply["answer"] == step["answer"]
                   for reply in json.loads(text[len(PREFIX):-len(SUFFIX)]))

    if not any(matches(text) for text in model_replies(mock)):
        return False
    for path in sandbox.glob(transcripts):
        items = [e for e in _events(path) if e.get("type") == "item_completed"]
        sent = [e for e in items if e["item"].get("id") == step["call"] and e["item"].get("questions")]
        received = [e for e in items if e["item"]["type"] == "UserMessage"
                    and any(matches(t.get("text")) for t in e["item"].get("content", []))]
        if len(sent) == len(received) == 1 and all(sent[0][k] == received[0][k] for k in ("thread_id", "turn_id")):
            return True
    return False


def completed(sandbox: Path, transcripts: str) -> bool:
    return any(e.get("type") == "task_complete" for path in sandbox.glob(transcripts) for e in _events(path))


def check_count(sandbox: Path, transcripts: str, mock: MockOpenAI, action: str) -> tuple[str, list[str]]:
    [path] = sandbox.glob(transcripts)
    events = _events(path)
    answers = sum(e.get("type") == "item_completed" and e["item"]["type"] == "UserMessage"
                  and PREFIX in str(e["item"]) for e in events)
    started = sum(e.get("type") == "task_started" for e in events)
    ended = sum(e.get("type") == "task_complete" for e in events)
    if action == "assert_expired":
        label = "late device keys did not send a message or start a new turn"
        valid = started == ended == 1 and answers == 0 and not model_replies(mock)
    else:
        label = "only one user answer was recorded while the original turn was active"
        valid = started == answers == 1 and ended == 0
    return label, [] if valid else [f"{started} turns, {ended} completed, {answers} replies"]
