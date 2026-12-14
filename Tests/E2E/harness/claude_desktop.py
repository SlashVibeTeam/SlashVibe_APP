"""Claude desktop app harness: listed in the plan, with no scenario yet."""

from __future__ import annotations

from harness.agent_harness import AgentHarness, app_bundle

HARNESS = AgentHarness(
    name="claude-desktop", agent="claude", program=app_bundle("Claude"),
    setup="the Claude desktop app, with the Claude Code it embeds",
    why_no_scenario="no scenario yet: not probed whether the Claude Code embedded in Claude.app honors "
                    "ANTHROPIC_BASE_URL, which decides whether the mock can stand in for its model")
