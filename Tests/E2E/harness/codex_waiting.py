"""Isolation, real rollout evidence and deadlines shared by the two Codex Desktop test paths."""

from __future__ import annotations

import contextlib
import json
import os
import signal
import subprocess
import threading
import time
from pathlib import Path

from harness.agent_harness import app_bundle
from harness.agent_process import AgentStartError
from harness.app import DEBUG_INPUT_KEY, DEBUG_PREFERENCES_KEY
from harness.codex_answer import Question, TOOL, tool_outputs
from harness.mock_llm import ToolCall
from harness.mock_openai import MockOpenAI, opens_the_conversation
from scenarios.loader import SessionSpec

BUNDLE = app_bundle("ChatGPT")
PROFILE = "codex-local-only.sb"
PLACEHOLDER = "http://127.0.0.1:9/v1"


def prepare(sandbox: Path) -> None:
    """SlashVibe installs hooks in this home before we know the mock's port."""
    codex = sandbox / ".codex"
    codex.mkdir()
    (sandbox / "tmp").mkdir()
    (codex / "config.toml").write_text(f'''model_provider = "local"
model = "gpt-6.3-astra"
approval_policy = "on-request"
sandbox_mode = "read-only"
check_for_update_on_startup = false
cli_auth_credentials_store = "file"
[model_providers.local]
name = "Local Waiting E2E"
base_url = "{PLACEHOLDER}"
wire_api = "responses"
[projects."{sandbox / 'work'}"]
trust_level = "trusted"
[analytics]
enabled = false
[features]
daemon_auto_start = false
daemon_updates = false
enable_request_compression = false
code_mode_host = true
''', encoding="utf-8")
    # Keep the log observer in the runner. Only the two children and their descendants are confined.
    home = Path.home().resolve()
    private = [".codex", "Library/Keychains", "Library/Application Support/Codex",
               "Library/Application Support/com.openai.codex", "Library/Application Support/SlashVibe"]
    rules = ['(version 1)', '(allow default)', '(deny network-outbound (remote ip "*:*"))',
             '(allow network-outbound (remote ip "localhost:*"))',
             '(deny file-read* file-write* (regex #"^/dev/(cu|tty)[.]"))',
             f'(deny file-write* (subpath {json.dumps(str(home))}))']
    rules += [f'(deny file-read* (subpath {json.dumps(str(home / name))}))' for name in private]
    (sandbox / PROFILE).write_text("\n".join(rules) + "\n", encoding="utf-8")


def host_launch(sandbox: Path, command: list[str], environment: dict[str, str]) -> tuple[list[str], dict[str, str]]:
    # Foundation writes hook trust keys with /tmp, while the real working directory is /private/tmp.
    # Preserve that spelling and let Codex derive its home. Never inherit login tokens or agent overrides.
    home = Path("/tmp") / sandbox.name
    if home.resolve() != sandbox.resolve() or not (home / PROFILE).is_file():
        raise ValueError("Expected a temporary Codex test home")
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home / "tmp") + "/",
               PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8", TERM="xterm-256color",
               XDG_CACHE_HOME=str(home / ".cache"), XDG_CONFIG_HOME=str(home / ".config"))
    for key in (DEBUG_INPUT_KEY, DEBUG_PREFERENCES_KEY):
        if key in environment:
            env[key] = environment[key]
    return ["/usr/bin/sandbox-exec", "-f", str(home / PROFILE), *command], env


def spawn(sandbox: Path, args: list[str], *, stdio: bool) -> subprocess.Popen:
    command, env = host_launch(sandbox, args, {})
    with (sandbox / "codex-process.log").open("wb") as output:
        return subprocess.Popen(command, cwd=sandbox / "work", env=env,
                                stdin=subprocess.PIPE if stdio else subprocess.DEVNULL,
                                stdout=subprocess.PIPE if stdio else output, stderr=output,
                                start_new_session=True, bufsize=0)


class DesktopSession:
    def __init__(self, sandbox: Path, spec: SessionSpec, gui: bool) -> None:
        self.sandbox, self.spec, self.gui = sandbox, spec, gui
        self.process: subprocess.Popen | None = None
        self.question: Question | None = None
        self.call = spec.turns[0] if spec.turns else None
        if (not isinstance(self.call, ToolCall) or self.call.name != TOOL or not isinstance(self.call.input, dict)
                or len(self.call.input.get("questions", [])) != 1):
            raise AgentStartError("A Codex Waiting scenario must start with one async question")
        self.release = threading.Event()
        self.expired = False
        # The bundled app-server must wait on the real hook. A mock delay there would hide
        # an early release and make it impossible to measure a no-device run.
        self.mock = MockOpenAI(turns=spec.turns, prompt=spec.prompt, before_reply=self._hold_turn if gui else None)

    def _hold_turn(self, body: dict) -> None:
        # An accepted tool call is not an answer. Delay only the mock's next reply, never the
        # real agent or an IPC message. A steer can then reach the same, still-active turn.
        if tool_outputs(body, self.call.id) and not self.release.wait(timeout=35):
            self.expired = True

    def _check(self) -> None:
        error = self.sandbox / "codex-server-error.txt"
        if error.is_file():
            raise ValueError(error.read_text(encoding="utf-8")[:400])
        if self.process.poll() is not None:
            raise ValueError(f"Codex exited ({self.process.returncode}): {self.screen_tail(400)}")
        if self.expired:
            raise TimeoutError("No device decision during the 35-second mock response window")

    def wait_for_question(self) -> None:
        deadline = time.monotonic() + (120 if self.gui else 18)
        while time.monotonic() < deadline:
            self._check()
            if any(opens_the_conversation(body, self.spec.prompt) for body in self.mock.requests):
                self.question = Question.find(self.sandbox, self.call)
                if self.question:
                    print(f"    ok   Codex issued {self.call.id} in turn {self.question.turn}", flush=True)
                    return
            time.sleep(0.1)
        raise TimeoutError(f"No matching async question in the test home; {len(self.mock.requests)} model requests")

    def verify_reply(self, step: dict) -> str:
        assert self.question is not None
        expected = step.get("answers")
        if step.get("acceptance_only") is True and expected is None:
            expected = []
        elif (not isinstance(expected, list) or not expected or "acceptance_only" in step
              or not all(isinstance(label, str) and label for label in expected)):
            raise ValueError("Specify non-empty answers or acceptance_only")
        if not set(expected) <= set(self.call.input["questions"][0]["options"]) or len(set(expected)) != len(expected):
            raise ValueError("Expected answers must be distinct labels of this question")
        self.release.set()
        duration = step.get("hook_duration_ms")
        if self.gui and duration is not None:
            raise ValueError("PostToolUse duration is available only on the app-server harness")
        # A silent screen can hold the hook for 30 seconds. The driver has an independent 55s bound.
        deadline = time.monotonic() + (40 if duration is not None else 12)
        receipt = self.sandbox / "codex-server-complete.json"
        while time.monotonic() < deadline:
            self._check()
            items = self.question.completed_items()
            if items is not None and (self.gui or receipt.is_file()):
                if not self.gui and json.loads(receipt.read_text()) != {
                        "threadId": self.question.thread, "turnId": self.question.turn, "status": "completed"}:
                    raise ValueError("The app-server receipt does not match the rollout")
                result = self.question.verify(self.mock.requests, self.spec.prompt, items, expected, via_hook=not self.gui)
                if not self.gui:
                    hook = self.question.verify_post_tool(self.sandbox / "codex-events.jsonl",
                                                         answered=bool(expected), duration_ms=duration)
                    result += f", {hook}"
                return result
            time.sleep(0.1)
        raise TimeoutError(f"No normal completion for turn {self.question.turn}")

    def screen_tail(self, size: int = 1500) -> str:
        path = self.sandbox / "codex-process.log"
        if not path.exists():
            return ""
        with path.open("rb") as log:
            log.seek(max(0, path.stat().st_size - size))
            return log.read().decode("utf-8", errors="replace")

    def stop(self) -> None:
        self.release.set()
        p = self.process
        if p is None:
            return
        if p.stdin:
            with contextlib.suppress(OSError):
                p.stdin.close()
        # Kill only the process group created by spawn. Do not look up or kill by app name.
        with contextlib.suppress(ProcessLookupError):
            os.killpg(p.pid, signal.SIGTERM)
        with contextlib.suppress(subprocess.TimeoutExpired):
            p.wait(timeout=3)
        with contextlib.suppress(ProcessLookupError):
            os.killpg(p.pid, signal.SIGKILL)
        p.wait(timeout=3)
        if p.stdout:
            p.stdout.close()


def launch(sandbox: Path, spec: SessionSpec, start, *, gui: bool):
    session = DesktopSession(sandbox, spec, gui)
    session.mock.start()
    try:
        config = sandbox / ".codex/config.toml"
        original = config.read_text(encoding="utf-8")
        if original.count(PLACEHOLDER) != 1:
            raise ValueError("The local test provider configuration changed")
        config.write_text(original.replace(PLACEHOLDER, session.mock.base_url + "/v1"), encoding="utf-8")
        session.process = start(sandbox, spec)
        session.wait_for_question()
        return session.mock, session
    except BaseException as error:
        session.stop()
        session.mock.stop()
        if isinstance(error, (AgentStartError, OSError, ValueError, KeyError, TypeError)):
            raise AgentStartError(str(error)) from error
        raise
