#!/usr/bin/env python3
"""End-to-end test runner, one harness per way an agent runs.

What runs for real: the packaged app (dist/SlashVibe.app) and the selected harnesses' agent programs, through the hooks
the app installs into each agent's settings. What is replaced: the model backend (a scripted mock on 127.0.0.1), the
user's home (a sandbox under /tmp), and the app's preferences (an isolated domain).

Usage: ./Scripts/testing/run_e2e.sh [--harnesses claude-cli,...] [--scenarios id1,id2] [--list] [--keep] [--verbose]
The last line is the verdict: `RESULT: PASS`, `RESULT: FAIL`, or `RESULT: INCOMPLETE`.
Exit status: 0 PASS; 1 FAIL; 2 INCOMPLETE, an unknown harness, or the app itself cannot run.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, Callable

E2E_ROOT = pathlib.Path(__file__).resolve().parent
if str(E2E_ROOT) not in sys.path:
    sys.path.insert(0, str(E2E_ROOT))

from harness.app import (  # noqa: E402
    DEBUG_INPUT_KEY,
    DEBUG_PREFERENCES_KEY,
    DEFAULT_PREFERENCES_DOMAIN,
    EXECUTABLE,
    OPEN_SESSION,
    PREFERENCES_DOMAIN,
    PREFERENCES_DOMAIN_ENVIRONMENT_KEY,
    AppLog,
    blocking_relay_count,
    child_environment,
    discard_preferences,
    missing_app_prerequisites,
    seed_preferences,
    wait_until,
)
from harness.agent_process import AgentProcess, AgentStartError  # noqa: E402
from harness.claude_cli import start_claude_cli  # noqa: E402
from harness.codex_cli import (  # noqa: E402
    desktop_running_reason,
    prepare_codex_home,
    start_codex_cli,
    stop_detached_processes,
)
from harness.opencode import (  # noqa: E402
    cleanup_opencode_sandbox,
    prepare_opencode_sandbox,
    start_opencode_cli,
)
from scenarios.loader import ScenarioCase, SessionSpec, load_scenarios_by_harness  # noqa: E402

SCENARIOS_ROOT = E2E_ROOT / "scenarios"
SCENARIOS_BY_HARNESS = load_scenarios_by_harness(SCENARIOS_ROOT)
PROGRAM_PATHS = (pathlib.Path("/Applications"), pathlib.Path.home() / "Applications")


@dataclasses.dataclass(frozen=True)
class Program:
    """Where a harness's agent program is on this machine: a command on PATH, or an app bundle."""

    label: str
    find: Callable[[], str | None]
    version: Callable[[str], str]

    def describe(self) -> str:
        found = self.find()
        if found is None:
            return f"{self.label} is not installed"
        return f"{self.label} {self.version(found)}"


def on_path(command: str) -> Program:
    def version(found: str) -> str:
        output = subprocess.run([found, "--version"], capture_output=True, text=True, timeout=20).stdout.strip()
        return output.splitlines()[0] if output else "(version unknown)"

    return Program(f"the {command} CLI", lambda: shutil.which(command), version)


def app_bundle(name: str) -> Program:
    def version(found: str) -> str:
        info = plistlib.loads((pathlib.Path(found) / "Contents" / "Info.plist").read_bytes())
        return str(info.get("CFBundleShortVersionString") or "(version unknown)")

    def find() -> str | None:
        return next((str(path / f"{name}.app") for path in PROGRAM_PATHS if (path / f"{name}.app").is_dir()), None)

    return Program(f"{name}.app", find, version)


@dataclasses.dataclass(frozen=True)
class AgentHarness:
    """One harness: one agent program, what its end-to-end run puts together, and what it needs to run."""

    name: str
    agent: str
    program: Program
    setup: str
    scenario: str | None
    why_no_scenario: str = ""
    installed: tuple[tuple[str, str], ...] = ()
    transcripts: str = ""
    start: Callable[[pathlib.Path, SessionSpec], tuple[Any, AgentProcess]] | None = None
    cases: tuple[ScenarioCase, ...] = ()
    prepare: Callable[[pathlib.Path], None] | None = None
    tool_result_markers: tuple[str, ...] = ('"tool_result"',)
    held_reason: Callable[[], str | None] | None = None
    clean_up: Callable[[pathlib.Path], None] | None = None

    def why_it_cannot_run(self) -> str | None:
        """None when the harness can run; otherwise the reason, for the plan."""
        if self.start is None:
            return self.why_no_scenario
        if self.program.find() is None:
            return f"it drives {self.program.label}, which is not installed"
        return self.held_reason() if self.held_reason is not None else None


def _start_claude_session(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[Any, AgentProcess]:
    return start_claude_cli(sandbox, prompt=spec.prompt, turns=spec.turns, permission_mode=spec.permission_mode)


def _start_codex_session(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[Any, AgentProcess]:
    return start_codex_cli(sandbox, spec=spec)


def _start_opencode_session(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[Any, AgentProcess]:
    return start_opencode_cli(
        sandbox,
        prompt=spec.prompt,
        turns=spec.turns,
        permission_mode=spec.permission_mode,
        sub_scripts=spec.sub_scripts,
    )


def _prepare_claude_home(sandbox: pathlib.Path) -> None:
    (sandbox / ".claude").mkdir(exist_ok=True)


_CLAUDE_CASES = tuple(SCENARIOS_BY_HARNESS.get("claude-cli", ()))
_CODEX_CASES = tuple(SCENARIOS_BY_HARNESS.get("codex-cli", ()))
_OPENCODE_CASES = tuple(SCENARIOS_BY_HARNESS.get("opencode", ()))


def _scenario_line(cases: tuple[ScenarioCase, ...]) -> str | None:
    return f"{len(cases)} scenario(s): {', '.join(c.id for c in cases)}" if cases else None

HARNESSES: dict[str, AgentHarness] = {
    "claude-cli": AgentHarness(
        name="claude-cli", agent="claude", program=on_path("claude"),
        setup="the claude CLI, interactive in a pseudo-terminal, against the mock Anthropic Messages service",
        scenario=_scenario_line(_CLAUDE_CASES),
        why_no_scenario="no scenario JSON found under Tests/E2E/scenarios/",
        installed=((".claude/settings.json", "slashvibe-claude-managed"),),
        transcripts=".claude/projects/**/*.jsonl",
        start=_start_claude_session if _CLAUDE_CASES else None,
        cases=_CLAUDE_CASES,
        prepare=_prepare_claude_home),
    "claude-desktop": AgentHarness(
        name="claude-desktop", agent="claude", program=app_bundle("Claude"),
        setup="the Claude desktop app, with the Claude Code it embeds",
        scenario=None,
        why_no_scenario="no scenario yet: not probed whether the Claude Code embedded in Claude.app honors "
                        "ANTHROPIC_BASE_URL, which decides whether the mock can stand in for its model"),
    "codex-cli": AgentHarness(
        name="codex-cli", agent="codex", program=on_path("codex"),
        setup="the codex CLI, interactive in a pseudo-terminal, against the mock OpenAI Responses service",
        scenario=_scenario_line(_CODEX_CASES),
        why_no_scenario="no scenario JSON found under Tests/E2E/scenarios/",
        # The trust entries are the other half of the installation: Codex skips an untrusted hook handler, and only a
        # trusted one calls the relay.
        installed=((".codex/hooks.json", "slashvibe-codex-managed"), (".codex/config.toml", "trusted_hash")),
        transcripts=".codex/sessions/**/rollout-*.jsonl",
        start=_start_codex_session if _CODEX_CASES else None,
        cases=_CODEX_CASES,
        prepare=prepare_codex_home,
        tool_result_markers=('"function_call_output"', '"custom_tool_call_output"'),
        held_reason=desktop_running_reason,
        clean_up=stop_detached_processes),
    "codex-desktop": AgentHarness(
        name="codex-desktop", agent="codex", program=app_bundle("ChatGPT"),
        setup="the ChatGPT desktop app", scenario=None,
        why_no_scenario="no scenario: its IPC lane is the ChatGPT.app main process, which a mock cannot stand in for "
                        "(docs/modules/AgentMonitoring/end-to-end-testing.md)"),
    "opencode": AgentHarness(
        name="opencode", agent="opencode", program=on_path("opencode"),
        setup="the opencode TUI in a pseudo-terminal and its sandbox background service, against the mock OpenAI-compatible service",
        scenario=_scenario_line(_OPENCODE_CASES),
        why_no_scenario="no scenario JSON found under Tests/E2E/scenarios/",
        installed=((".config/opencode/plugins/slashvibe/server.js", "slashvibe-opencode-managed"),),
        start=_start_opencode_session if _OPENCODE_CASES else None,
        cases=_OPENCODE_CASES,
        prepare=prepare_opencode_sandbox,
        clean_up=cleanup_opencode_sandbox),
}


def transcript_holds(sandbox: pathlib.Path, harness: AgentHarness, expected: str) -> pathlib.Path | None:
    """The agent's transcript file whose tool result records `expected`. The line of the tool call itself does not count:
    it is written whether or not the answer ever came back."""
    for path in sorted(sandbox.glob(harness.transcripts)):
        for line in path.read_text(errors="replace").splitlines():
            if any(marker in line for marker in harness.tool_result_markers) and expected in line:
                return path
    return None


class Run:
    """One scenario case's run, from its sandbox to its verdict."""

    def __init__(self, harness: AgentHarness, case: ScenarioCase, keep: bool, verbose: bool) -> None:
        self.harness = harness
        self.case = case
        self.keep = keep
        self.verbose = verbose
        self.failures: list[str] = []
        self.sandbox: pathlib.Path | None = None
        self.app_log: AppLog | None = None
        self.sessions: dict[str, tuple[Any, AgentProcess]] = {}
        self.session_specs: dict[str, SessionSpec] = {spec.name: spec for spec in case.sessions}
        self._log_cursor = 0

    def passed(self, what: str) -> None:
        print(f"    ok   {what}", flush=True)

    def failed(self, what: str, evidence: list[str]) -> None:
        print(f"    FAIL {what}", flush=True)
        for line in evidence[:20]:
            print(f"         {line[:400]}", flush=True)
        self.failures.append(what)

    def press(self, app: subprocess.Popen, key: str, settle: float = 0.25) -> None:
        assert app.stdin is not None
        app.stdin.write((key + "\n").encode())
        app.stdin.flush()
        time.sleep(settle)

    def _run_step(self, app: subprocess.Popen, step: dict[str, Any]) -> None:
        assert self.sandbox is not None and self.app_log is not None and self.harness.start is not None
        sandbox, log, harness = self.sandbox, self.app_log, self.harness
        action = step["action"]

        if action == "start_session":
            name = str(step.get("session") or self.case.sessions[0].name)
            spec = self.session_specs[name]
            try:
                mock, agent = harness.start(sandbox, spec)
            except AgentStartError as error:
                self.failed(f"started session '{name}'", [str(error)])
                return
            self.sessions[name] = (mock, agent)
            self.passed(f"started session '{name}'")

        elif action == "wait_blocking_relay":
            count = int(step.get("count", 1))
            timeout = float(step.get("timeout", 60))
            ok = wait_until(lambda: blocking_relay_count(sandbox) >= count, timeout)
            if ok:
                self.passed(f"blocking relay active (count >= {count})")
            else:
                evidence = [f"blocking relays: {blocking_relay_count(sandbox)}"]
                for name, (mock, agent) in self.sessions.items():
                    evidence.append(f"session '{name}' requests: {len(mock.requests)}")
                    evidence += agent.screen_tail(400).splitlines()[-6:]
                # An approval the hook lane let through is the usual reason nothing waits here, and it is said here.
                evidence += log.tail(12, category="agent")
                self.failed(f"blocking relay active (count >= {count})", evidence)

        elif action == "wait_no_blocking_relay":
            timeout = float(step.get("timeout", 20))
            ok = wait_until(lambda: blocking_relay_count(sandbox) == 0, timeout)
            if ok:
                self.passed("blocking relay cleared (count == 0)")
            else:
                self.failed("blocking relay cleared (count == 0)", [
                    f"blocking relays still alive: {blocking_relay_count(sandbox)}",
                ])

        elif action == "wait_screen":
            name = str(step.get("session") or self.case.sessions[0].name)
            _, agent = self.sessions[name]
            needle = str(step["contains"])
            timeout = float(step.get("timeout", 30))
            ok = wait_until(lambda: needle in agent.screen(), timeout)
            if ok:
                self.passed(f"session '{name}' screen matched '{needle}'")
            else:
                self.failed(f"session '{name}' screen matched '{needle}'", agent.screen()[-600:].splitlines()[-10:])

        elif action == "wait_glob":
            pattern = str(step["pattern"])
            timeout = float(step.get("timeout", 20))
            ok = wait_until(lambda: any(sandbox.glob(pattern)), timeout)
            if ok:
                matched = [str(p.relative_to(sandbox)) for p in sorted(sandbox.glob(pattern))]
                self.passed(f"sandbox matches '{pattern}': {matched[0]}")
            else:
                self.failed(f"sandbox matches '{pattern}'", [f"no file matched {pattern} under {sandbox}"])

        elif action == "assert_no_log":
            needle = str(step["contains"])
            start_idx = self._log_cursor if step.get("after_cursor", False) else 0
            hits = log.matches(needle, start_index=start_idx)
            if not hits:
                self.passed(f"no log matched '{needle}'")
            else:
                self.failed(f"no log matched '{needle}'", hits)

        elif action == "open_detail":
            attempts = int(step.get("attempts", 20))
            start_idx = self._log_cursor if step.get("after_cursor") else 0
            opened = None
            for _ in range(attempts):
                self.press(app, OPEN_SESSION, settle=0.75)
                opened = log.wait_for("Screen navigation page=detail", timeout=0.01, start_index=start_idx)
                if opened:
                    break
            if opened:
                self._log_cursor = log.cursor()
                self.passed(f"the device opens the session: {opened}")
            else:
                self.failed("the device opens the session", log.tail(12, category="display"))

        elif action == "device_keys":
            delay = float(step.get("delay", 0.0))
            if delay > 0:
                time.sleep(delay)
            settle = float(step.get("settle", 0.25))
            self._log_cursor = log.cursor()
            keys = [str(k) for k in step["keys"]]
            for key in keys:
                self.press(app, key, settle=settle)
            self.passed(f"sent device keys: {', '.join(keys)}")

        elif action == "terminal_keys":
            name = str(step.get("session") or self.case.sessions[0].name)
            _, agent = self.sessions[name]
            self._log_cursor = log.cursor()
            time.sleep(float(step.get("delay", 0.0)))
            agent.send(str(step["text"]))
            self.passed(f"sent terminal input to session '{name}'")

        elif action == "wait_log":
            needle = str(step["contains"])
            timeout = float(step.get("timeout", 15))
            start_idx = self._log_cursor if step.get("after_cursor", True) else 0
            hit = log.wait_for(needle, timeout=timeout, start_index=start_idx)
            if hit:
                self._log_cursor = log.cursor()
                self.passed(f"log matched '{needle}'")
            else:
                self.failed(f"log matched '{needle}'", log.tail(15, category=step.get("category")))

        elif action == "assert_tool_result":
            name = str(step.get("session") or self.case.sessions[0].name)
            mock, _ = self.sessions[name]
            expected = step["contains"]
            needles = [expected] if isinstance(expected, str) else [str(x) for x in expected]
            timeout = float(step.get("timeout", 30))
            ok = wait_until(
                lambda: all(any(n in content for content in mock.tool_results()) for n in needles),
                timeout,
            )
            if ok:
                self.passed(f"session '{name}' tool_result contains {needles}")
            else:
                self.failed(f"session '{name}' tool_result contains {needles}", [
                    f"model requests: {len(mock.requests)}",
                    f"tool results: {mock.tool_results()}",
                ])

        elif action == "assert_request":
            name = str(step.get("session") or self.case.sessions[0].name)
            mock, _ = self.sessions[name]
            expected = step["contains"]
            needles = [expected] if isinstance(expected, str) else [str(x) for x in expected]
            timeout = float(step.get("timeout", 30))

            def request_holds() -> bool:
                messages = [json.dumps(message, ensure_ascii=False)
                            for body in mock.requests for message in (body.get("messages") or [])]
                return all(any(needle in message for message in messages) for needle in needles)

            ok = wait_until(request_holds, timeout)
            if ok:
                self.passed(f"session '{name}' model request carries {needles}")
            else:
                self.failed(f"session '{name}' model request carries {needles}", [
                    f"model requests: {len(mock.requests)}",
                ])

        elif action == "assert_transcript":
            expected = str(step["contains"])
            timeout = float(step.get("timeout", 10))
            found = wait_until(lambda: transcript_holds(sandbox, harness, expected) is not None, timeout)
            if found:
                path = transcript_holds(sandbox, harness, expected)
                assert path is not None
                self.passed(f"transcript holds '{expected}': {path.relative_to(sandbox)}")
            else:
                self.failed(f"transcript holds '{expected}'",
                            [str(p.relative_to(sandbox)) for p in sorted(sandbox.glob(harness.transcripts))]
                            or ["no transcript file"])

        elif action == "sleep":
            time.sleep(float(step["seconds"]))

        else:
            self.failed(f"unknown step action: {action}", [])

    def _report_mock_notes(self) -> None:
        """The mock's remarks go beside a failure, and only then. A turn that names a tool the agent left out of its request
        is the usual reason a step waits for something that never comes."""
        if not self.failures:
            return
        for name, (mock, _) in self.sessions.items():
            for remark in mock.notes:
                print(f"       note session '{name}': {remark[:400]}", flush=True)

    def exercise(self, app: subprocess.Popen) -> None:
        assert self.sandbox is not None and self.app_log is not None and self.harness.start is not None
        sandbox, log, harness = self.sandbox, self.app_log, self.harness

        activated = log.wait_for("runtime activation: on", timeout=30)
        if activated:
            self.passed("the app activates monitoring from the sandbox")
        else:
            self.failed("the app activates monitoring from the sandbox",
                        log.tail(15) + ["(no log line says 'runtime activation: on')"])

        def holds(path: pathlib.Path, needle: str) -> bool:
            return path.is_file() and needle in path.read_text(errors="replace")

        marks = [(sandbox / path, needle) for path, needle in harness.installed]
        installed = wait_until(lambda: all(holds(path, needle) for path, needle in marks), 30)
        if installed:
            self.passed(f"the app installs its hooks for {harness.agent} into the sandbox")
        else:
            self.failed(f"the app installs its hooks for {harness.agent} into the sandbox",
                        [f"{path.relative_to(sandbox)} does not hold {needle!r}" for path, needle in marks
                         if not holds(path, needle)] + log.tail(15))

        took_over = log.wait_for("Device window simulator active", timeout=60)
        if took_over:
            self.passed("the simulated device takes over the device endpoint")
        else:
            self.failed("the simulated device takes over the device endpoint",
                        log.tail(40)
                        + ["A SlashVibe device that is ready takes the endpoint over from the simulated one: unplug it."])

        for step in self.case.steps:
            if self.failures:
                break
            self._run_step(app, step)
            self._report_mock_notes()

        if not self.failures and app.poll() is not None:
            self.failed(f"the app stayed running (exited with status {app.returncode})", log.tail(15))

    def go(self) -> bool:
        harness = self.harness
        assert harness.start is not None
        # Short on purpose: the app's hook socket lives under the home, and a Unix socket path is limited to 104 bytes.
        sandbox = pathlib.Path(tempfile.mkdtemp(prefix="sv-e2e-", dir="/tmp")).resolve()
        self.sandbox = sandbox
        work = sandbox / "work"
        work.mkdir()
        for rel_path, content in self.case.files:
            target = work / rel_path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
        # What the agent's home needs before the app starts: the app writes into that home too.
        if harness.prepare is not None:
            harness.prepare(sandbox)
        seed_preferences(sandbox, harness.agent)
        app = None
        app_output = open(sandbox / "app-output.log", "w")
        try:
            app = subprocess.Popen(
                # Window state is not restored: it would come from the user's real preferences.
                [str(EXECUTABLE), "-ApplePersistenceIgnoreState", "YES"],
                stdin=subprocess.PIPE, stdout=app_output, stderr=subprocess.STDOUT,
                env=child_environment(sandbox, {DEBUG_INPUT_KEY: "stdin", DEBUG_PREFERENCES_KEY: PREFERENCES_DOMAIN}),
                cwd=str(work))
            self.app_log = AppLog(app.pid)
            self.exercise(app)
            if self.verbose:
                for line in self.app_log.tail(60):
                    print(f"         {line[:300]}", flush=True)
            return not self.failures
        finally:
            # Read each agent's screen while it still runs: stopping it replaces the screen with its exit banner.
            screens = {name: agent.screen_tail() for name, (_, agent) in self.sessions.items()}
            for _, agent in self.sessions.values():
                agent.stop()
            # What an agent left running outside its process group must not outlive the sandbox it belongs to.
            if harness.clean_up is not None:
                harness.clean_up(sandbox)
            if app is not None:
                app.terminate()
                try:
                    app.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    app.kill()
                    app.wait(timeout=8)
            discard_preferences()
            if self.app_log:
                self.app_log.dump(sandbox / "app-log.log")
                self.app_log.stop()
            # The model's request record is the events surface: keep it beside the app's log for whoever reads the sandbox.
            for name, (mock, _) in self.sessions.items():
                (sandbox / f"mock-{name}.requests.jsonl").write_text(
                    "".join(json.dumps(body) + "\n" for body in mock.requests), encoding="utf-8")
            for mock, _ in self.sessions.values():
                mock.stop()
            app_output.close()
            if self.failures:
                report = [f"  sandbox kept at {sandbox}"]
                report += [f"    {line}" for line in (sandbox / "app-output.log").read_text(errors="replace").splitlines()[-10:]]
                for name, screen in screens.items():
                    report += [f"    agent '{name}' screen:", *[f"    {line}" for line in screen.splitlines()[-20:]]]
                print("\n".join(report), flush=True)
            elif not self.keep:
                shutil.rmtree(sandbox, ignore_errors=True)
            else:
                print(f"  sandbox kept at {sandbox}", flush=True)


def selected_harnesses(requested: list[str] | None) -> list[AgentHarness]:
    """The harnesses asked for, or — when none was — every harness that has a scenario."""
    if requested:
        return [HARNESSES[name] for name in requested]
    return [harness for harness in HARNESSES.values() if harness.start is not None]


def print_plan(selected: list[AgentHarness], requested: bool) -> tuple[list[AgentHarness], list[tuple[AgentHarness, str]]]:
    """Say what will run and what will not, before anything does."""
    running: list[AgentHarness] = []
    held: list[tuple[AgentHarness, str]] = []
    for harness in selected:
        reason = harness.why_it_cannot_run()
        if reason:
            held.append((harness, reason))
        else:
            running.append(harness)
    names = ", ".join(selected and [harness.name for harness in selected]) or "none"
    print(f"end-to-end run — harnesses {'requested' if requested else 'with a scenario'}: {names}", flush=True)
    print("harnesses that will run:", flush=True)
    for harness in running:
        print(f"  {harness.name} ({harness.agent})", flush=True)
        print(f"    drives: {harness.program.describe()}", flush=True)
        print(f"    for real: {harness.setup}; the packaged Debug app (dist/SlashVibe.app); the hooks the app installs", flush=True)
        print("    replaced: the model backend (a mock on 127.0.0.1); the user's home (a sandbox under /tmp); "
              "the app's preferences (a domain of the run's own)", flush=True)
        print(f"    scenario: {harness.scenario}", flush=True)
    if not running:
        print("  none", flush=True)
    print("harnesses that will not run:", flush=True)
    for harness, reason in held:
        tail = "" if requested else " — not asked for, so skipped"
        print(f"  {harness.name} ({harness.agent}): {reason}; on this machine: {harness.program.describe()}{tail}", flush=True)
    unselected = [f"{harness.name} ({harness.agent})" for harness in HARNESSES.values() if harness not in selected]
    if unselected:
        print(f"  {', '.join(unselected)}: not selected (--harnesses names the harnesses to test)", flush=True)
    if not held and not unselected:
        print("  none", flush=True)
    return running, held


def verdict(failed: list[str], held: list[tuple[AgentHarness, str]]) -> str:
    """`PASS` when every harness that was asked for ran and passed; `FAIL` when one that ran failed; `INCOMPLETE` when nothing
    failed but an asked-for harness could not run."""
    if failed:
        return "FAIL"
    return "INCOMPLETE" if held else "PASS"


def running_run_is_exclusive() -> str | None:
    """None when this is the only end-to-end run; otherwise the other run, as pid and command.

    Every run keeps the app's preferences on one domain of a fixed name, so two runs at once overwrite each other's
    consent and the provider planes stop or start mid-scenario.
    """
    output = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    own = str(os.getpid())
    for line in output.splitlines():
        pid, _, command = line.strip().partition(" ")
        if pid == own or "Tests/E2E/runner.py" not in command:
            continue
        # A shell whose command line quotes this path is not a run: the interpreter named in argv[0] is.
        interpreter = command.split()[0].lower()
        if "python" not in interpreter and "pypy" not in interpreter:
            continue
        return f"pid {pid}: {command.strip()[:160]}"
    return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="End-to-end run of Agent Monitor, one harness per way an agent runs.")
    parser.add_argument("--harnesses", default="",
                        help="the harnesses to test, comma-separated (known: " + ", ".join(HARNESSES) + "); "
                             "default: every harness that has a scenario")
    parser.add_argument("--scenarios", default="",
                        help="optional comma-separated scenario ids to run within the selected harnesses")
    parser.add_argument("--list", action="store_true", help="print the plan and exit")
    parser.add_argument("--keep", action="store_true", help="keep each sandbox home after a passing run")
    parser.add_argument("--verbose", action="store_true", help="print the app's log lines after each scenario")
    args = parser.parse_args(argv)

    requested = [name.strip() for name in args.harnesses.split(",") if name.strip()] or None
    unknown = [name for name in (requested or []) if name not in HARNESSES]
    if unknown:
        print(f"unknown harness: {', '.join(unknown)} (known: {', '.join(HARNESSES)})", file=sys.stderr)
        return 2

    missing = missing_app_prerequisites()
    if missing and not args.list:
        print("the end-to-end run cannot start — the app side is not ready:", file=sys.stderr)
        for item in missing:
            print(f"  - {item}", file=sys.stderr)
        return 2

    other_run = None if args.list or PREFERENCES_DOMAIN != DEFAULT_PREFERENCES_DOMAIN else running_run_is_exclusive()
    if other_run:
        print("the end-to-end run cannot start — another end-to-end run is active:", file=sys.stderr)
        print(f"  - {other_run}", file=sys.stderr)
        print("  Both runs would share the app's preferences domain and overwrite each other's consent; "
              "wait for it to finish, or name a domain of your own with "
              f"{PREFERENCES_DOMAIN_ENVIRONMENT_KEY}=<domain>.", file=sys.stderr)
        return 2

    selected = selected_harnesses(requested)
    if PREFERENCES_DOMAIN != DEFAULT_PREFERENCES_DOMAIN:
        print(f"preferences domain: {PREFERENCES_DOMAIN} (named by {PREFERENCES_DOMAIN_ENVIRONMENT_KEY})", flush=True)
    running, held = print_plan(selected, requested is not None)
    if missing:
        print("the app side is not ready, so nothing can run:", flush=True)
        for item in missing:
            print(f"  - {item}", flush=True)
    if args.list:
        return 0

    scenario_filter = {s.strip() for s in args.scenarios.split(",") if s.strip()} or None

    failed: list[str] = []
    started_all = time.monotonic()
    if not running:
        print("nothing to run.", flush=True)
    for harness in running:
        cases = [c for c in harness.cases if scenario_filter is None or c.id in scenario_filter]
        print(f"\n[{harness.name}] ({len(cases)} scenario(s))", flush=True)
        started = time.monotonic()
        harness_passed = True
        for case in cases:
            print(f"  -- {case.id}: {case.summary}", flush=True)
            case_started = time.monotonic()
            passed = Run(harness, case, args.keep, args.verbose).go()
            print(f"  RESULT {case.id}: {'PASS' if passed else 'FAIL'} ({time.monotonic() - case_started:.1f}s)", flush=True)
            if not passed:
                harness_passed = False
        print(f"RESULT {harness.name}: {'PASS' if harness_passed else 'FAIL'} ({time.monotonic() - started:.1f}s)", flush=True)
        if not harness_passed:
            failed.append(harness.name)

    for harness, reason in held:
        print(f"asked for, not run: {harness.name} — {reason}", flush=True)
    unmet = f"; {len(held)} asked-for harness{'es' if len(held) != 1 else ''} did not run" if held else ""
    print(f"\nRESULT: {verdict(failed, held)} ({len(running)} harness{'es' if len(running) != 1 else ''} run, "
          f"{time.monotonic() - started_all:.1f}s){unmet}", flush=True)
    if failed:
        return 1
    return 2 if held else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
