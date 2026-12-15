"""Loader for declarative JSON E2E scenario cases."""

from __future__ import annotations

import dataclasses
import json
import pathlib
from typing import Any

from harness.mock_llm import Turn, load_turns


@dataclasses.dataclass(frozen=True)
class SessionSpec:
    """One agent session launched inside a scenario."""

    name: str
    prompt: str
    turns: tuple[Turn, ...]
    permission_mode: str | None = None    # the agent CLI's own permission mode; None leaves its default
    mode: str | None = None               # the agent CLI's own collaboration mode; None leaves its default
    sub_scripts: tuple[tuple[str, tuple[Turn, ...]], ...] = ()


@dataclasses.dataclass(frozen=True)
class ScenarioCase:
    id: str
    harness: str
    summary: str
    sessions: tuple[SessionSpec, ...]
    steps: tuple[dict[str, Any], ...]
    source: pathlib.Path
    files: tuple[tuple[str, str], ...] = ()
    simulator: bool = True


def _load_sub_scripts(raw: Any) -> tuple[tuple[str, tuple[Turn, ...]], ...]:
    if not raw:
        return ()
    return tuple((str(item["prompt"]), load_turns(item["turns"])) for item in raw)


SESSION_KEYS = {"name", "prompt", "turns", "permission_mode", "mode", "sub_scripts"}
# The scenario's own fields. A scenario without `sessions` is one session itself, so it carries the session's fields as well.
SCENARIO_KEYS = {"id", "harness", "summary", "sessions", "steps", "files", "simulator"}
ONE_SESSION_SCENARIO_KEYS = SCENARIO_KEYS | SESSION_KEYS


def _reject_unknown_keys(item: dict[str, Any], allowed: set[str], where: str, source: pathlib.Path) -> None:
    """A field nothing reads is refused rather than dropped: a scenario that names one has a bug, and a scenario that
    runs without the field it meant to set fails later, where the reason cannot be seen."""
    unknown = sorted(set(item) - allowed)
    if unknown:
        raise ValueError(f"{source.name}: {where} has {', '.join(unknown)}, which nothing reads; "
                         f"known here: {', '.join(sorted(allowed))}")


def _load_sessions(data: dict[str, Any], source: pathlib.Path) -> tuple[SessionSpec, ...]:
    """`sessions` lists several; without it the scenario's own `prompt` and `turns` are one session, named `main`."""
    if "sessions" in data:
        # The session fields belong to each session: at the top level a scenario with `sessions` reads none of them.
        _reject_unknown_keys(data, SCENARIO_KEYS, "the scenario", source)
        items, default_name = data["sessions"], "session"
        for index, item in enumerate(items):
            _reject_unknown_keys(item, SESSION_KEYS, f"session {index + 1}", source)
    else:
        _reject_unknown_keys(data, ONE_SESSION_SCENARIO_KEYS, "the scenario", source)
        items, default_name = [data], "main"
    return tuple(
        SessionSpec(
            name=str(item.get("name") or default_name or f"session-{index + 1}"),
            prompt=str(item["prompt"]),
            turns=load_turns(item["turns"]),
            permission_mode=str(item["permission_mode"]) if item.get("permission_mode") else None,
            mode=str(item["mode"]) if item.get("mode") else None,
            sub_scripts=_load_sub_scripts(item.get("sub_scripts")),
        )
        for index, item in enumerate(items)
    )


def load_scenario(path: pathlib.Path) -> ScenarioCase:
    data = json.loads(path.read_text(encoding="utf-8"))
    raw_files = data.get("files") or {}
    simulator = data.get("simulator", True)
    if not isinstance(simulator, bool):
        raise ValueError(f"{path.name}: simulator must be a boolean")
    if not simulator and any(step["action"] in {"device_keys", "open_detail"} for step in data["steps"]):
        raise ValueError(f"{path.name}: a scenario without a simulator cannot send device keys")
    return ScenarioCase(
        id=str(data["id"]),
        harness=str(data["harness"]),
        summary=str(data["summary"]),
        sessions=_load_sessions(data, path),
        steps=tuple(dict(step) for step in data["steps"]),
        source=path,
        simulator=simulator,
        files=tuple((str(name), str(content)) for name, content in raw_files.items()),
    )


def load_scenarios_by_harness(root: pathlib.Path) -> dict[str, list[ScenarioCase]]:
    grouped: dict[str, list[ScenarioCase]] = {}
    for path in sorted(root.rglob("*.json")):
        case = load_scenario(path)
        grouped.setdefault(case.harness, []).append(case)
    return grouped
