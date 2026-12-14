"""OpenCode CLI harness: interactive TUI in a PTY against a sandbox-local OpenAI-compatible mock."""

from __future__ import annotations

import json
import os
import pathlib
import signal
import subprocess
import threading
import time

from harness.agent_harness import AgentHarness, on_path
from harness.agent_process import AgentProcess
from harness.app import child_environment
from harness.mock_openai_compatible import MockOpenAICompatible, MockOpenAICompatibleSession
from scenarios.loader import SessionSpec

_SANDBOX_MOCKS: dict[pathlib.Path, MockOpenAICompatible] = {}
_SANDBOX_PERMISSION: dict[pathlib.Path, str | None] = {}
_LOCK = threading.Lock()


def prepare_opencode_sandbox(sandbox: pathlib.Path) -> None:
    """Create the OpenCode config root so SlashVibe's HookInstaller recognizes the CLI and installs plugins."""
    (sandbox / ".config" / "opencode").mkdir(parents=True, exist_ok=True)


def _get_or_start_mock(sandbox: pathlib.Path, permission_mode: str | None) -> MockOpenAICompatible:
    with _LOCK:
        existing = _SANDBOX_MOCKS.get(sandbox)
        if existing is not None:
            # Sessions of one sandbox share one provider config: a later session cannot ask for another shell policy.
            if _SANDBOX_PERMISSION.get(sandbox) != permission_mode:
                raise ValueError(
                    f"sessions of one OpenCode sandbox share one config; "
                    f"session asks permission_mode={permission_mode!r}, the sandbox has "
                    f"{_SANDBOX_PERMISSION.get(sandbox)!r}")
            return existing
        mock = MockOpenAICompatible().start()
        _SANDBOX_MOCKS[sandbox] = mock
        _SANDBOX_PERMISSION[sandbox] = permission_mode

    shell_policy = "allow" if permission_mode == "allow" else "ask"
    config_path = sandbox / ".config" / "opencode" / "opencode.json"
    config = {
        "$schema": "https://opencode.ai/config.json",
        "model": "mock/scripted",
        "small_model": "mock/scripted",
        "provider": {
            "mock": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "Mock",
                "options": {
                    "baseURL": mock.base_url,
                    "apiKey": "sk-opencode-e2e-mock",
                },
                "models": {
                    "scripted": {
                        "name": "Scripted",
                        "tool_call": True,
                    }
                },
            }
        },
        "permission": {
            "shell": shell_policy,
        },
    }
    config_path.write_text(json.dumps(config, indent=2), encoding="utf-8")
    return mock


def _wait_for_service(sandbox: pathlib.Path, work: pathlib.Path, timeout: float = 30) -> None:
    """Start the sandbox's background service and wait until a service record names a live process.

    The service loads the installed plugin at boot. Starting it before the TUI, as a user's already-running service
    would be, keeps the first turn's events outside the plugin's own start-up window.
    """
    env = child_environment(sandbox, {})
    subprocess.run(["opencode", "service", "start"], cwd=str(work), env=env, capture_output=True, timeout=timeout)
    service_file = sandbox / ".local" / "state" / "opencode" / "service.json"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            pid = int(json.loads(service_file.read_text(encoding="utf-8")).get("pid") or 0)
        except (OSError, ValueError):
            pid = 0
        if pid > 1 and subprocess.run(["ps", "-p", str(pid), "-o", "pid="], capture_output=True).returncode == 0:
            return
        time.sleep(0.1)
    raise RuntimeError(f"the sandbox's opencode service did not start; {service_file} names no live process")


def _wait_for_tui_ready(sandbox: pathlib.Path, pid: int, process: AgentProcess, timeout: float = 30) -> None:
    """Wait until the TUI reports itself: its plugin writes `<state>/opencode-viewers/<pid>.json` once the TUI runs."""
    viewers = sandbox / "Library/Application Support/SlashVibe/AgentMonitor/state/opencode-viewers"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for record in viewers.glob("*.json"):
            try:
                if json.loads(record.read_text(encoding="utf-8")).get("pid") == pid:
                    return
            except (OSError, ValueError):
                continue
        time.sleep(0.1)
    raise RuntimeError(f"the TUI never reported a viewer record; screen:\n{process.screen()[-1500:]}")


def start_opencode_cli(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[MockOpenAICompatibleSession, AgentProcess]:
    """Start the `opencode` TUI in a PTY against the sandbox's shared MockOpenAICompatible server.

    The service starts first, the TUI second, and the prompt is typed once the TUI reports itself: an
    `opencode --prompt` startup sends the turn before the service's plugin has subscribed, which loses the first
    turn's frames.
    """
    work = sandbox / "work"
    mock = _get_or_start_mock(sandbox, spec.permission_mode)
    session_view = mock.register(spec.prompt, spec.turns)
    for sub_prompt, sub_turns in spec.sub_scripts:
        mock.register(sub_prompt, sub_turns)

    _wait_for_service(sandbox, work)
    process = AgentProcess(
        ["opencode", "--prompt", spec.prompt, str(work)],
        child_environment(sandbox, {"TERM": "xterm-256color"}),
        work,
    )
    return session_view, process


def cleanup_opencode_sandbox(sandbox: pathlib.Path) -> None:
    """Stop the sandbox's background `opencode serve --service` and its shared mock server."""
    env = child_environment(sandbox, {})
    work = sandbox / "work"
    cwd = str(work) if work.is_dir() else str(sandbox)
    try:
        subprocess.run(["opencode", "service", "stop"], cwd=cwd, env=env, capture_output=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        pass

    # Fallback: if the service record still names a live `opencode serve` process, terminate it directly.
    service_file = sandbox / ".local" / "state" / "opencode" / "service.json"
    if service_file.is_file():
        try:
            pid = int(json.loads(service_file.read_text(encoding="utf-8")).get("pid") or 0)
            if pid > 1:
                cmd = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True, timeout=5).stdout
                if "opencode serve" in cmd:
                    os.kill(pid, signal.SIGTERM)
        except (ValueError, OSError, subprocess.SubprocessError):
            pass

    with _LOCK:
        mock = _SANDBOX_MOCKS.pop(sandbox, None)
        _SANDBOX_PERMISSION.pop(sandbox, None)
    if mock is not None:
        mock.stop()


HARNESS = AgentHarness(
    name="opencode", agent="opencode", program=on_path("opencode"),
    setup="the opencode TUI in a pseudo-terminal and its sandbox background service, against the mock OpenAI-compatible service",
    installed=((".config/opencode/plugins/slashvibe/server.js", "slashvibe-opencode-managed"),),
    start=start_opencode_cli,
    prepare=prepare_opencode_sandbox,
    clean_up=cleanup_opencode_sandbox)
