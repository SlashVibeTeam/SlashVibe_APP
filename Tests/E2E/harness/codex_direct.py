"""An independent CLI session owns its rollout and uses the permission hook."""

from harness.codex_cli import terminal_harness

HARNESS = terminal_harness(
    name="codex-cli", shared=False,
    setup="the Codex CLI in a pseudo-terminal with a separate mock provider per session")
