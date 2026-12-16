"""What a harness is, for the runner and for every driver under `harness/`."""

from __future__ import annotations

import dataclasses
import pathlib
import plistlib
import shutil
import subprocess
from typing import Any, Callable, Protocol

from scenarios.loader import ScenarioCase, SessionSpec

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


class AgentSession(Protocol):
    """The agent surface observed by the runner, either a terminal or a desktop window."""

    def screen(self) -> str: ...
    def screen_tail(self, size: int = 1500) -> str: ...
    def stop(self) -> None: ...


@dataclasses.dataclass(frozen=True)
class AgentHarness:
    """One harness: one agent program, what its end-to-end run puts together, and what it needs to run.

    A driver module under `harness/` exports one as `HARNESS`; the runner gives it the scenarios that name it
    (`cases`, and `scenario`, the line the plan prints), so a module declares neither.
    """

    name: str
    agent: str
    program: Program
    setup: str
    why_no_scenario: str = ""
    installed: tuple[tuple[str, str], ...] = ()
    transcripts: str = ""
    start: Callable[[pathlib.Path, SessionSpec], tuple[Any, AgentSession]] | None = None
    prepare: Callable[[pathlib.Path], None] | None = None
    tool_result_markers: tuple[str, ...] = ('"tool_result"',)
    held_reason: Callable[[], str | None] | None = None
    clean_up: Callable[[pathlib.Path], None] | None = None
    scenario: str | None = None
    cases: tuple[ScenarioCase, ...] = ()

    def why_it_cannot_run(self) -> str | None:
        """None when the harness can run; otherwise the reason, for the plan."""
        if self.start is None:
            return self.why_no_scenario or "no scenario JSON found under Tests/E2E/scenarios/"
        if self.program.find() is None:
            return f"it drives {self.program.label}, which is not installed"
        return self.held_reason() if self.held_reason is not None else None
