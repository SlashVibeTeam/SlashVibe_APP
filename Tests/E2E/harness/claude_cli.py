"""Claude CLI harness: interactive PTY process against a local MockAnthropic server."""

from __future__ import annotations

import json
import pathlib

from harness.agent_harness import AgentHarness, on_path
from harness.agent_process import AgentProcess
from harness.app import child_environment
from harness.mock_anthropic import MockAnthropic
from scenarios.loader import SessionSpec


def prepare_claude_home(sandbox: pathlib.Path) -> None:
    """The directory the app writes its hooks into. It has to exist before the app starts."""
    (sandbox / ".claude").mkdir(exist_ok=True)


def start_claude_cli(sandbox: pathlib.Path, spec: SessionSpec) -> tuple[MockAnthropic, AgentProcess]:
    """Start the `claude` CLI in a PTY against a scripted MockAnthropic server.

    `spec.permission_mode` is the CLI's own `--permission-mode`. A scenario about approval names it: which requests
    reach the hooks depends on the mode, and the CLI's default has moved between versions.
    """
    work = sandbox / "work"
    mock = MockAnthropic(turns=spec.turns, prompt=spec.prompt).start()
    api_key = "sk-ant-e2e-probe"
    (sandbox / ".claude.json").write_text(json.dumps({
        "hasCompletedOnboarding": True,
        "theme": "dark",
        "customApiKeyResponses": {"approved": [api_key], "rejected": []},
        "projects": {str(work): {"allowedTools": [], "hasTrustDialogAccepted": True, "projectOnboardingSeenCount": 1}},
    }))
    process = AgentProcess(
        ["claude", *(["--permission-mode", spec.permission_mode] if spec.permission_mode else []), spec.prompt],
        child_environment(sandbox, {
            "ANTHROPIC_BASE_URL": mock.base_url,
            "ANTHROPIC_API_KEY": api_key,
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "TERM": "xterm-256color",
        }),
        work)
    return mock, process


HARNESS = AgentHarness(
    name="claude-cli", agent="claude", program=on_path("claude"),
    setup="the claude CLI, interactive in a pseudo-terminal, against the mock Anthropic Messages service",
    installed=((".claude/settings.json", "slashvibe-claude-managed"),),
    transcripts=".claude/projects/**/*.jsonl",
    start=start_claude_cli,
    prepare=prepare_claude_home)
