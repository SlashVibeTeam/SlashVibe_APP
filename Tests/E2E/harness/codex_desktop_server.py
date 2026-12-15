"""A fresh stdio app-server from ChatGPT.app. This exercises the bundled engine without the GUI or its IPC router."""

from __future__ import annotations

import json
import os
import select
import subprocess
import threading
import time
from pathlib import Path

from harness.agent_harness import AgentHarness
from harness.agent_process import AgentStartError
from harness.codex_waiting import BUNDLE, host_launch, launch, prepare, spawn
from scenarios.loader import SessionSpec

MODEL = "gpt-6.3-astra"
RUN_TIMEOUT = 55
MAX_EVENT_BYTES = 4 * 1024 * 1024


def _binary() -> Path | None:
    bundle = BUNDLE.find()
    if not bundle:
        return None
    resources = Path(bundle) / "Contents" / "Resources"
    # Use only this installation's CLI, including its older flat bundle layout.
    for relative in ("codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex-cli/bin/codex", "codex"):
        path = resources / relative
        if path.is_file() and os.access(path, os.X_OK) and path.resolve().is_relative_to(resources.resolve()):
            return path
    return None


def held_reason() -> str | None:
    if _binary() is None:
        return "ChatGPT.app has no executable bundled Codex app-server"
    if not Path("/usr/bin/sandbox-exec").is_file():
        return "sandbox-exec is required to isolate the Codex app-server and SlashVibe"
    return None


def _run_turn(server: subprocess.Popen, sandbox: Path, prompt: str) -> dict:
    """Only the tested application and provider can supply answers. The driver sends one initial prompt."""
    assert server.stdin and server.stdout
    deadline = time.monotonic() + RUN_TIMEOUT
    work = (sandbox / "work").resolve()

    def remaining() -> float:
        timeout = deadline - time.monotonic()
        if timeout <= 0:
            raise TimeoutError(f"Codex did not complete the turn in {RUN_TIMEOUT}s")
        return timeout

    def send(method: str, params: dict, request_id: int | None = None) -> None:
        message = {"method": method, "params": params}
        if request_id is not None:
            message["id"] = request_id
        data = memoryview((json.dumps(message, ensure_ascii=False) + "\n").encode())
        while data:
            if not select.select([], [server.stdin], [], remaining())[1]:
                raise TimeoutError(f"Codex did not accept {method}")
            data = data[os.write(server.stdin.fileno(), data[:4096]):]

    def events():
        # Read raw bytes so a truncated line from an unresponsive server cannot block readline past the deadline.
        buffer = bytearray()
        with (sandbox / "codex-events.jsonl").open("wb", buffering=0) as log:
            while select.select([server.stdout], [], [], remaining())[0]:
                block = os.read(server.stdout.fileno(), 65536)
                if not block:
                    raise RuntimeError(f"Codex closed stdout before completion (exit {server.poll()})")
                log.write(block)
                buffer.extend(block)
                while (newline := buffer.find(b"\n")) >= 0:
                    if newline > MAX_EVENT_BYTES:
                        raise ValueError("Oversized Codex event")
                    event = json.loads(buffer[:newline])
                    del buffer[:newline + 1]
                    if not isinstance(event, dict):
                        raise ValueError("Expected a JSON object from Codex")
                    if "error" in event:
                        raise RuntimeError(f"Codex RPC failed: {str(event['error'])[:400]}")
                    if "method" in event and "id" in event:
                        raise RuntimeError(f"Unexpected Codex server request: {event['method']}")
                    yield event
                if len(buffer) > MAX_EVENT_BYTES:
                    raise ValueError("Unterminated Codex event exceeds the size limit")
        raise TimeoutError(f"Codex did not complete the turn in {RUN_TIMEOUT}s")

    stream = events()

    def request(method: str, params: dict, request_id: int) -> dict:
        send(method, params, request_id)
        for event in stream:
            if "id" not in event:
                continue
            if event["id"] != request_id or not isinstance(event.get("result"), dict):
                raise ValueError(f"Unexpected Codex response to {method}")
            return event["result"]
        raise RuntimeError(f"Codex did not respond to {method}")

    os.set_blocking(server.stdin.fileno(), False)
    hello = request("initialize", {
        "clientInfo": {"name": "slashvibe_e2e", "title": "SlashVibe Waiting", "version": "1.0.0"},
        "capabilities": {"experimentalApi": True},
    }, 1)
    if Path(hello["codexHome"]).resolve() != (sandbox / ".codex").resolve():
        raise RuntimeError("Codex did not select the isolated CODEX_HOME")
    send("initialized", {})
    session = request("thread/start", {
        "model": MODEL, "modelProvider": "local", "cwd": str(work),
        "approvalPolicy": "on-request", "sandbox": "read-only",
    }, 2)
    if (session["modelProvider"] != "local" or session["model"] != MODEL
            or Path(session["cwd"]).resolve() != work or session["approvalPolicy"] != "on-request"
            or session["sandbox"]["type"] != "readOnly"):
        raise RuntimeError("Codex did not apply the requested local provider, workspace or read-only policy")
    thread_id = session["thread"]["id"]
    if not isinstance(thread_id, str) or not thread_id:
        raise ValueError("Missing Codex thread ID")
    started = request("turn/start", {"threadId": thread_id, "input": [{"type": "text", "text": prompt}]}, 3)
    turn_id = started["turn"]["id"]
    if not isinstance(turn_id, str) or not turn_id:
        raise ValueError("Missing Codex turn ID")
    for event in stream:
        if event.get("method") != "turn/completed":
            continue
        params = event["params"]
        turn = params["turn"]
        if params["threadId"] != thread_id or turn["id"] != turn_id:
            raise ValueError("Codex completed a different thread or turn")
        if turn["status"] != "completed" or turn.get("error") is not None:
            raise RuntimeError(f"Codex turn ended with {turn['status']}: {str(turn.get('error'))[:400]}")
        return {"threadId": thread_id, "turnId": turn_id, "status": "completed"}
    raise RuntimeError("Missing Codex turn completion")


def start_server(sandbox: Path, spec: SessionSpec) -> subprocess.Popen:
    binary = _binary()
    if not binary:
        raise AgentStartError("The bundled Codex executable is missing")
    server = spawn(sandbox, [str(binary), "app-server", "--listen", "stdio://"], stdio=True)

    def drive() -> None:
        try:
            outcome = json.dumps(_run_turn(server, sandbox, spec.prompt))
            name = "codex-server-complete.json"
        except Exception as error:
            outcome = f"{type(error).__name__}: {error}"
            name = "codex-server-error.txt"
        # The runner reads the result concurrently and owns process-group cleanup.
        pending = sandbox / "codex-server-result.tmp"
        pending.write_text(outcome, encoding="utf-8")
        pending.replace(sandbox / name)

    threading.Thread(target=drive, daemon=True, name="codex-app-server").start()
    return server


HARNESS = AgentHarness(
    name="codex-desktop-server", agent="codex", program=BUNDLE,
    setup="the Codex app-server bundled with ChatGPT.app over stdio, without the desktop GUI or its IPC router",
    installed=((".codex/hooks.json", "slashvibe-codex-managed"),),
    transcripts=".codex/sessions/**/rollout-*.jsonl",
    tool_result_markers=('"function_call_output"',),
    prepare=prepare, held_reason=held_reason, host_launch=host_launch,
    start=lambda sandbox, spec: launch(sandbox, spec, start_server, gui=False))
