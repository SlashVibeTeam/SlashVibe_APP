"""Real ChatGPT.app, isolated local model. Only sending the initial prompt requires a person."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

from harness.agent_harness import AgentHarness
from harness.agent_process import AgentStartError
from harness.codex_waiting import BUNDLE, host_launch, launch, prepare, spawn
from scenarios.loader import SessionSpec

OPT_IN = "SLASHVIBE_E2E_CODEX_DESKTOP"


def held_reason() -> str | None:
    if os.environ.get(OPT_IN) != "1":
        return f"semi-automatic Desktop run: set {OPT_IN}=1 in a dedicated macOS test account"
    if not Path("/usr/bin/sandbox-exec").is_file():
        return "sandbox-exec is required for the local-only Desktop run"
    # A URL or a second launch could be forwarded to a user's existing window.
    try:
        names = subprocess.check_output(["/bin/ps", "-axo", "comm="], text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return "could not verify that the desktop app is closed"
    if any(re.search(r"/(ChatGPT|Codex)\.app/Contents/MacOS/[^/]+$", name.strip()) for name in names.splitlines()):
        return "ChatGPT or Codex Desktop is already running; no existing window can be used for this test"
    return None


def start_desktop(sandbox: Path, spec: SessionSpec) -> subprocess.Popen:
    reason = held_reason()
    if reason:
        raise AgentStartError(reason)
    executable = Path(BUNDLE.find()) / "Contents/MacOS/ChatGPT"
    process = spawn(sandbox, [str(executable), f"--user-data-dir={sandbox / 'desktop-profile'}",
                              "-ApplePersistenceIgnoreState", "YES"], stdio=False)
    print(f"    In the new isolated Codex Desktop window only, open {sandbox / 'work'}.\n"
          f"    Send this prompt within 120 seconds: {spec.prompt}\n"
          "    Do not sign in or answer the question. SlashVibe will press the device keys.", flush=True)
    return process


HARNESS = AgentHarness(
    name="codex-desktop", agent="codex", program=BUNDLE,
    setup="the ChatGPT.app GUI with a local Responses provider; operator sends the initial prompt",
    installed=((".codex/hooks.json", "slashvibe-codex-managed"),),
    transcripts=".codex/sessions/**/rollout-*.jsonl",
    prepare=prepare, held_reason=held_reason, host_launch=host_launch,
    start=lambda sandbox, spec: launch(sandbox, spec, start_desktop, gui=True))
