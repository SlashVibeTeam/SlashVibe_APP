"""Codex CLI harness: interactive PTY process against a local MockOpenAI server.

The sandbox's `~/.codex` is prepared before the app starts (`prepare_codex_home`): the app defers its hook installation
until that directory exists, and it appends the hooks switch and the trust entries to the same `config.toml`. A direct
session names its mock on the command line. A shared terminal needs the URL in the sandbox configuration.
"""

from __future__ import annotations

import pathlib
import re
import subprocess
import time
from functools import partial

from harness.agent_harness import AgentHarness, on_path
from harness.agent_process import AgentProcess, AgentStartError
from harness.app import child_environment, wait_until
from harness.mock_llm import ToolCall
from harness.mock_openai import MockOpenAI
from scenarios.loader import SessionSpec

PROVIDER = "e2e"
PROVIDER_NAME = "SlashVibe end-to-end mock"
UNBOUND_URL = "http://127.0.0.1:9/v1"
MODEL = "mock-model"
# The sandbox policy that goes with an `--ask-for-approval` value: `never` decides on its own, every other policy asks
# before a command writes, which is what a scenario about approval needs to see.
SANDBOX_POLICY = {"never": "workspace-write"}
DEFAULT_SANDBOX_POLICY = "read-only"
# The composer placeholder, drawn in the TUI's first frame. That frame says "loading": the app server behind the TUI is
# still starting, and keys typed now are taken in later, together, as one pasted draft.
COMPOSER = "Ask Codex to do anything"
START_TIMEOUT = 30.0
# How long the TUI may take to draw a reaction to one key.
KEY_TIMEOUT = 3.0
MODE_TIMEOUT = 5.0
# How long the TUI has to draw nothing for its start-up to count as over.
QUIET = 0.5
# Longer than the window in which the TUI takes keys for one paste.
KEY_GAP = 0.4


def desktop_running_reason() -> str | None:
    """Why a run cannot prove the CLI channel while the Codex desktop app is open. The app's GUI channel then holds every
    session by the threads table, and a CLI window no longer decides which session is shown, so the scenarios would pass
    with the window detection broken."""
    commands = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True).stdout
    host = next((line.strip() for line in commands.splitlines()
                 if re.search(r"/(ChatGPT|Codex)\.app/Contents/MacOS/[A-Za-z]+$", line)), None)
    if host is None:
        return None
    return (f"the Codex desktop app is running ({host}): with it open the GUI channel holds every session by the threads "
            "table, and the run would prove nothing about a CLI window; quit it")


def prepare_codex_home(sandbox: pathlib.Path) -> None:
    """The Codex home the app and the CLI share in the sandbox. The directory must exist before the app starts (the app
    defers its hook installation until it does); the provider and the project trust are the CLI's first-run answers,
    given in advance. The project is keyed by the working directory as the CLI reports it, the resolved path. `base_url`
    is a placeholder. A direct session overrides it on the command line, a shared one in the configuration."""
    work = sandbox / "work"
    (sandbox / ".codex").mkdir()
    (sandbox / ".codex" / "config.toml").write_text(
        # A second terminal can otherwise open the updater after the first writes its version cache.
        "check_for_update_on_startup = false\n"
        f'model_provider = "{PROVIDER}"\n'
        f'model = "{MODEL}"\n'
        "\n"
        f"[model_providers.{PROVIDER}]\n"
        f'name = "{PROVIDER_NAME}"\n'
        f'base_url = "{UNBOUND_URL}"\n'
        'wire_api = "responses"\n'
        "\n"
        f'[projects."{work}"]\n'
        'trust_level = "trusted"\n',
        encoding="utf-8")


def bind_mock(sandbox: pathlib.Path, base_url: str, policy: str | None, *, async_questions: bool = False) -> None:
    """Bind one sandbox to one loopback provider, preserving the app's hook trust entries."""
    config = sandbox / ".codex/config.toml"
    contents = config.read_text(encoding="utf-8")
    if contents.count(UNBOUND_URL) != 1:
        raise AgentStartError("expected a fresh Codex sandbox with a single mock URL")
    contents = contents.replace(UNBOUND_URL, base_url + "/v1")
    # The real TUI exposes the async tool only for models that advertise it in the bundled catalog.
    if async_questions:
        contents = contents.replace(f'model = "{MODEL}"', 'model = "gpt-6.3-astra"')
    if policy:
        contents = (f'approval_policy = "{policy}"\n'
                    f'sandbox_mode = "{SANDBOX_POLICY.get(policy, DEFAULT_SANDBOX_POLICY)}"\n' + contents)
    config.write_text(contents, encoding="utf-8")


def app_spelled(path: pathlib.Path) -> str:
    """The spelling the app gives a sandbox path. Foundation's standardized path drops a leading `/private` when what
    remains exists (`/private/tmp/x` → `/tmp/x`), and the sandbox is the resolved `/private/tmp/...`."""
    private = pathlib.Path("/private")
    if path.is_relative_to(private):
        dropped = pathlib.Path("/") / path.relative_to(private)
        if dropped.exists():
            return str(dropped)
    return str(path)


def wait_for_start(process: AgentProcess) -> None:
    """Until the TUI has drawn its first frame and then stopped drawing: its start-up screen animates while the app
    server behind it starts."""
    if not wait_until(lambda: COMPOSER in process.screen() and MODEL in process.screen(), START_TIMEOUT):
        raise AgentStartError(f"the codex TUI did not load {MODEL}; screen: {process.screen_tail(600)}")
    drawn = len(process.raw())
    drawn_at = time.monotonic()
    deadline = drawn_at + START_TIMEOUT
    while time.monotonic() < deadline:
        time.sleep(0.05)
        if len(process.raw()) != drawn:
            drawn, drawn_at = len(process.raw()), time.monotonic()
        elif time.monotonic() - drawn_at >= QUIET:
            return
    raise AgentStartError(f"the codex TUI kept drawing for {START_TIMEOUT:.0f}s; screen: {process.screen_tail(600)}")


def switch_mode(process: AgentProcess, mode: str) -> None:
    """Put the TUI into `mode` with the mode's slash command; the CLI has no flag for it. Each key waits for the one
    before to show on screen, and the mode's name in the status line confirms the switch: a session that quietly stayed
    in the default mode fails further on, where the reason cannot be seen."""
    label = f"{mode.capitalize()} mode"
    wait_for_start(process)
    drawn = len(process.raw())
    process.send(f"/{mode}")
    if not wait_until(lambda: len(process.raw()) != drawn, KEY_TIMEOUT):
        raise AgentStartError(f"the codex TUI took no command; screen: {process.screen_tail(600)}")
    time.sleep(KEY_GAP)
    mark = len(process.screen())
    process.send("\r")
    if not wait_until(lambda: label in process.screen()[mark:], MODE_TIMEOUT):
        raise AgentStartError(f"the codex TUI did not switch to {label}; screen: {process.screen_tail(600)}")


_shared_providers: dict[pathlib.Path, MockOpenAI] = {}


def start_codex_cli(sandbox: pathlib.Path, spec: SessionSpec, *, shared: bool = False) -> tuple[MockOpenAI, AgentProcess]:
    """Start the `codex` CLI in a PTY against a scripted MockOpenAI server.

    `permission_mode` is the CLI's own `--ask-for-approval`. A scenario about approval names it: which requests reach
    the hooks depends on the policy, and the CLI's default has moved between versions. `mode` is the CLI's own
    collaboration mode; the CLI has no flag for it, so it is typed as a slash command and the prompt is typed after it.
    """
    work = sandbox / "work"
    mock = MockOpenAI(turns=spec.turns, prompt=spec.prompt).start()
    policy = spec.permission_mode or ""
    if shared:
        # A -c override detaches the TUI. Shared sessions use one provider URL per sandbox
        # and distinct opening prompts to identify their mock scripts.
        try:
            if sandbox in _shared_providers:
                _shared_providers[sandbox].add_session(mock)
            else:
                async_questions = any(isinstance(turn, ToolCall) and turn.name == "functions.request_user_input_async"
                                      for turn in spec.turns)
                bind_mock(sandbox, mock.base_url, spec.permission_mode, async_questions=async_questions)
                _shared_providers[sandbox] = mock
        except (OSError, ValueError, AgentStartError) as error:
            mock.stop()
            raise AgentStartError(f"cannot configure Codex: {error}") from error
        command = ["codex"]
    else:
        command = ["codex", "--cd", str(work), "--sandbox", SANDBOX_POLICY.get(policy, DEFAULT_SANDBOX_POLICY)]
        if spec.permission_mode:
            command += ["--ask-for-approval", spec.permission_mode]
        command += ["-c", f'model_providers.{PROVIDER}.base_url="{mock.base_url}/v1"']
    if spec.mode is None:
        command.append(spec.prompt)
    # The trust entries the app wrote into `config.toml` are keyed by the hooks file's path as the app spells the home
    # (`/tmp/...`: Foundation drops the leading `/private` of the resolved sandbox). Codex builds the same key from
    # `HOME` as it is spelled, so it is given the app's spelling and no `CODEX_HOME`: with the resolved path, or with
    # `CODEX_HOME` set in any spelling, the CLI stops at "Hooks need review" and runs no hook.
    process = AgentProcess(
        command, child_environment(sandbox, {"TERM": "xterm-256color", "HOME": app_spelled(sandbox)}), work)
    if spec.mode is not None:
        try:
            switch_mode(process, spec.mode)
        except AgentStartError:
            process.stop()
            mock.stop()
            raise
        # The TUI takes keys that arrive together as pasted text, and a newline in pasted text submits nothing:
        # the prompt goes first, then the Enter on its own.
        process.send(spec.prompt)
        time.sleep(KEY_GAP)
        process.send("\r")
    return mock, process


def stop_detached_processes(sandbox: pathlib.Path) -> None:
    """End what the CLI leaves behind outside its process group. A TUI start launches a detached app-server daemon and
    its updater loop for the Codex home; they outlive the TUI, the daemon ignores SIGTERM, and both keep holding the
    sandbox. The sandbox's name is in their command line and in nobody else's."""
    _shared_providers.pop(sandbox, None)
    listing = subprocess.run(["ps", "-axo", "pid=,args="], capture_output=True, text=True).stdout
    for line in listing.splitlines():
        pid, _, arguments = line.strip().partition(" ")
        if sandbox.name in arguments and " app-server" in arguments:
            subprocess.run(["kill", "-KILL", pid], capture_output=True)


def terminal_harness(*, name: str, setup: str, shared: bool) -> AgentHarness:
    return AgentHarness(
        name=name, agent="codex", program=on_path("codex"),
        setup=setup,
        # The trust entries are the other half of the installation: Codex skips an untrusted hook handler, and only a
        # trusted one calls the relay.
        installed=((".codex/hooks.json", "slashvibe-codex-managed"), (".codex/config.toml", "trusted_hash")),
        transcripts=".codex/sessions/**/rollout-*.jsonl",
        start=partial(start_codex_cli, shared=shared),
        prepare=prepare_codex_home,
        tool_result_markers=('"function_call_output"', '"custom_tool_call_output"'),
        held_reason=None if shared else desktop_running_reason,
        clean_up=stop_detached_processes)
