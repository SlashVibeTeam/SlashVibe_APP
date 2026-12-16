"""The default CLI launch shares the daemon with SlashVibe.

The native approval and the daemon subscription prove terminal ownership even with ChatGPT open.
"""

from harness.codex_cli import terminal_harness

HARNESS = terminal_harness(
    name="codex-cli-shared", shared=True,
    setup="the Codex TUI and its shared daemon with the mock provider in config.toml")
