"""Run a separate copy of the installed ChatGPT desktop app against the sandbox's Responses mock."""

from __future__ import annotations

from contextlib import ExitStack
import json
import os
import pathlib
import select
import subprocess
import sys
import time

from harness.agent_harness import AgentHarness, app_bundle
from harness.agent_process import AgentStartError
from harness.app import child_environment, wait_until
from harness.codex_cli import PROVIDER_NAME, app_spelled, bind_mock, prepare_codex_home
from harness.mock_openai import MockOpenAI
from scenarios.loader import SessionSpec

PROGRAM = app_bundle("ChatGPT")

# Chromium reads commands on fd 3 and writes replies on fd 4. Map the descriptors after exec of the
# child interpreter so no Python code runs between fork and exec in the multithreaded runner.
_LAUNCH = """
import os, sys
os.dup2(int(sys.argv[1]), 3)
os.dup2(int(sys.argv[2]), 4)
os.execv(sys.argv[3], sys.argv[3:])
"""


class DesktopWindow:
    """Only the test child inherits the pipe. No open debugging port or access to other windows."""

    def __init__(self, sandbox: pathlib.Path, base_url: str) -> None:
        bundle = PROGRAM.find()
        if not bundle:
            raise AgentStartError("ChatGPT.app is not installed")
        self.sandbox = sandbox
        self.use_ax = os.environ.get("SLASHVIBE_E2E_DESKTOP_AX") == "1"
        profile = sandbox / "profile"
        temp = sandbox / "tmp"
        profile.mkdir()
        temp.mkdir()
        # Codex resolves an explicit CODEX_HOME to /private/tmp. Hook trust keys use
        # the /tmp spelling that SlashVibe wrote, so let Codex derive it from HOME.
        home = app_spelled(sandbox / ".codex")
        proxy = "http://127.0.0.1:9"
        env = child_environment(sandbox, {
            "HOME": app_spelled(sandbox), "TMPDIR": str(temp) + "/",
            "CODEX_SQLITE_HOME": home, "CODEX_ELECTRON_USER_DATA_PATH": str(profile),
            "CODEX_APP_SERVER_OPENAI_BASE_URL": base_url + "/v1",
            "CODEX_APP_SERVER_CHATGPT_BASE_URL": base_url + "/chatgpt",
            "CODEX_ELECTRON_DISABLE_QUIT_CONFIRMATION": "1",
            "HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "NO_PROXY": "localhost,127.0.0.1",
        })
        command = [str(pathlib.Path(bundle) / "Contents/MacOS/ChatGPT"), f"--user-data-dir={profile}",
                   # When macOS occludes the isolated window, the first-run page can stay blank.
                   "--disable-backgrounding-occluded-windows",
                   "--remote-debugging-pipe", "--use-mock-keychain", "--disable-background-networking",
                   f"--proxy-server={proxy}", "--proxy-bypass-list=localhost;127.0.0.1", "--disable-component-update"]
        if self.use_ax:
            # Without activation Electron can expose only the window chrome.
            command.append("--force-renderer-accessibility")
        incoming, self._write = os.pipe()
        self._read, outgoing = os.pipe()
        try:
            with (sandbox / "desktop.log").open("wb") as log:
                self.process = subprocess.Popen(
                    [sys.executable, "-c", _LAUNCH, str(incoming), str(outgoing), *command],
                    cwd=sandbox / "work", env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                    pass_fds=(incoming, outgoing), start_new_session=True)
        except OSError:
            os.close(self._write)
            os.close(self._read)
            raise
        finally:
            os.close(incoming)
            os.close(outgoing)
        self._sequence = 0
        self._buffer = bytearray()
        self._session = ""
        self._last_screen = ""

    def _call(self, method: str, **params) -> dict:
        self._sequence += 1
        command = {"method": method, "id": self._sequence, "params": params}
        if not method.startswith("Target."):
            command["sessionId"] = self._session
        deadline = time.monotonic() + 8
        try:
            frame = json.dumps(command).encode() + b"\0"
            if os.write(self._write, frame) != len(frame):
                raise AgentStartError(f"partial desktop command: {method}")
            while time.monotonic() < deadline:
                if b"\0" not in self._buffer:
                    if not select.select([self._read], [], [], max(0, deadline - time.monotonic()))[0]:
                        break
                    data = os.read(self._read, 65536)
                    if not data:
                        raise AgentStartError("ChatGPT closed the test pipe, see desktop.log")
                    self._buffer.extend(data)
                    continue
                message, _, self._buffer = self._buffer.partition(b"\0")
                reply = json.loads(message)
                if reply.get("id") != self._sequence:
                    continue
                if "error" in reply:
                    raise AgentStartError(f"{method} failed: {reply['error']}")
                return reply["result"]
        except (OSError, ValueError) as error:
            raise AgentStartError(f"desktop pipe failed during {method}: {error}") from error
        raise AgentStartError(f"no desktop reply to {method}")

    def _evaluate(self, expression: str):
        result = self._call("Runtime.evaluate", expression=expression, returnByValue=True)
        if "exceptionDetails" in result:
            raise AgentStartError(f"desktop control query failed: {result['exceptionDetails']['text']}")
        return result["result"].get("value")

    def screen(self) -> str:
        self._last_screen = self._evaluate("document.body?.innerText ?? ''")
        return self._last_screen

    def screen_tail(self, size: int = 1500) -> str:
        # Failure reporting must still work if the child has disconnected.
        return self._last_screen[-size:]

    def click(self, label: str) -> bool:
        if self.use_ax:
            self.press_accessibility(label)
            return True
        return self._click_control(label)

    def _click_control(self, label: str) -> bool:
        # The approval buttons include a second line for the keyboard shortcut.
        return self._evaluate("""(() => {
            const label = %s;
            const controls = [...document.querySelectorAll('button,[role=radio]')].filter(el =>
                el.getBoundingClientRect().height && !el.disabled && el.ariaDisabled !== 'true' &&
                (el.ariaLabel === label || el.innerText.split('\\n')[0].trim() === label));
            if (controls.length !== 1) return false;
            controls[0].click();
            return true;
        })()""" % json.dumps(label))

    def press_accessibility(self, label: str) -> None:
        probe = pathlib.Path.home() / "Applications/SlashVibe Screen Probe.app"
        if not probe.is_dir():
            raise AgentStartError("run ./Scripts/testing/install_screen_probe.sh before using Accessibility")
        output = self.sandbox / "probe-result"
        output.write_text("", encoding="utf-8")
        try:
            # A failed or timed-out press may already have reached ChatGPT. Never retry it.
            result = subprocess.run(
                ["open", "-n", "-g", "-W", "--stdout", str(output), str(probe), "--args",
                 str(self.process.pid), str(self.sandbox), label],
                timeout=10, capture_output=True, text=True)
            receipt = output.read_text(encoding="utf-8").strip()
        except (OSError, subprocess.TimeoutExpired) as error:
            raise AgentStartError(f"Accessibility probe failed: {error}") from error
        if receipt != "pressed":
            raise AgentStartError(f"AXPress {label} failed: {receipt or result.stderr or 'no receipt'}")
        print(f"    AXPress confirmed for {label}", flush=True)

    def start(self, spec: SessionSpec) -> None:
        sessions = {}

        def locate() -> bool:
            for page in self._call("Target.getTargets")["targetInfos"]:
                if page["type"] != "page" or page["url"].split("?")[0] != "app://-/index.html":
                    continue
                target = page["targetId"]
                if target not in sessions:
                    sessions[target] = self._call("Target.attachToTarget", targetId=target, flatten=True)["sessionId"]
                self._session = sessions[target]
                text = self.screen()
                if PROVIDER_NAME in text or "What type of work do you do?" in text:
                    return True
            return False

        if not wait_until(locate, 35):
            raise AgentStartError("ChatGPT did not show the test window, see desktop.log")
        if "What type of work do you do?" in self.screen() and not wait_until(lambda: self._click_control("Skip"), 5):
            raise AgentStartError("could not skip the test profile's preference picker")
        if not wait_until(lambda: PROVIDER_NAME in self.screen(), 15):
            raise AgentStartError("the mock provider is not visible, no prompt sent")
        if spec.mode == "plan":
            if not wait_until(lambda: self._click_control("Add files and more"), 6) or not wait_until(
                    lambda: self._click_control("Plan mode"), 5):
                raise AgentStartError("could not enter Plan mode")
            if not wait_until(lambda: "Plan" in self.screen().splitlines(), 5):
                raise AgentStartError("ChatGPT did not show the Plan indicator")
        elif spec.mode is not None:
            raise AgentStartError(f"unsupported desktop mode {spec.mode}")
        if not wait_until(lambda: self._evaluate("""(() => {
            const inputs = [...document.querySelectorAll('[contenteditable=true]')].filter(x => x.clientHeight);
            if (inputs.length !== 1) return false;
            inputs[0].focus();
            return document.activeElement === inputs[0];
        })()"""), 6):
            raise AgentStartError("no unique visible desktop composer")
        self._call("Input.insertText", text=spec.prompt)
        if not wait_until(lambda: spec.prompt in self.screen() and self._click_control("Send"), 6):
            raise AgentStartError("the test prompt could not be sent")

    def stop(self) -> None:
        os.close(self._write)
        os.close(self._read)
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)


def start(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[MockOpenAI, DesktopWindow]:
    try:
        with ExitStack() as cleanup:
            mock = MockOpenAI(turns=spec.turns, prompt=spec.prompt).start()
            cleanup.callback(mock.stop)
            bind_mock(sandbox, mock.base_url, spec.permission_mode or "on-request")
            window = DesktopWindow(sandbox, mock.base_url)
            cleanup.callback(window.stop)
            window.start(spec)
            cleanup.pop_all()
            return mock, window
    except (OSError, AgentStartError) as error:
        raise AgentStartError(f"ChatGPT test session failed: {error}") from error


HARNESS = AgentHarness(
    name="codex-desktop", agent="codex", program=PROGRAM,
    setup="the installed ChatGPT app in a fresh profile with a loopback Responses provider",
    installed=((".codex/hooks.json", "slashvibe-codex-managed"), (".codex/config.toml", "trusted_hash")),
    transcripts=".codex/sessions/**/rollout-*.jsonl",
    tool_result_markers=('"function_call_output"', '"custom_tool_call_output"'),
    prepare=prepare_codex_home, start=start)
