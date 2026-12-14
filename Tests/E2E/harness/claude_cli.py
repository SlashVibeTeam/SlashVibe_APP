"""Claude CLI harness: interactive PTY process against a local MockAnthropic server."""

from __future__ import annotations

import json
import pathlib
from typing import Sequence

from harness.agent_process import AgentProcess
from harness.app import child_environment
from harness.mock_anthropic import MockAnthropic
from harness.mock_llm import Turn


def start_claude_cli(
    sandbox: pathlib.Path,
    prompt: str,
    turns: Sequence[Turn],
    permission_mode: str | None = None,
) -> tuple[MockAnthropic, AgentProcess]:
    """Start the `claude` CLI in a PTY against a scripted MockAnthropic server.

    `permission_mode` is the CLI's own `--permission-mode`. A scenario about approval names it: which requests reach
    the hooks depends on the mode, and the CLI's default has moved between versions.
    """
    work = sandbox / "work"
    mock = MockAnthropic(turns=turns, prompt=prompt).start()
    api_key = "sk-ant-e2e-probe"
    (sandbox / ".claude.json").write_text(json.dumps({
        "hasCompletedOnboarding": True,
        "theme": "dark",
        "customApiKeyResponses": {"approved": [api_key], "rejected": []},
        "projects": {str(work): {"allowedTools": [], "hasTrustDialogAccepted": True, "projectOnboardingSeenCount": 1}},
    }))
    process = AgentProcess(
        ["claude", *(["--permission-mode", permission_mode] if permission_mode else []), prompt],
        child_environment(sandbox, {
            "ANTHROPIC_BASE_URL": mock.base_url,
            "ANTHROPIC_API_KEY": api_key,
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "TERM": "xterm-256color",
        }),
        work)
    return mock, process
