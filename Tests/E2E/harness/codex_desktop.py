"""ChatGPT desktop app harness for Codex: listed in the plan, with no scenario."""

from __future__ import annotations

from harness.agent_harness import AgentHarness, app_bundle

HARNESS = AgentHarness(
    name="codex-desktop", agent="codex", program=app_bundle("ChatGPT"),
    setup="the ChatGPT desktop app",
    why_no_scenario="no scenario: its IPC lane is the ChatGPT.app main process, which a mock cannot stand in for "
                    "(docs/modules/AgentMonitoring/end-to-end-testing.md)")
