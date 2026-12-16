# A mock URL can change which process owns a Codex session

## Symptom

Screen approves or denies a command in the CLI suite. Starting Codex normally leaves the approval in the terminal. An async question may appear in the terminal without a corresponding Screen choice.

## Root cause

On codex-cli 0.177.4, passing the mock URL with `-c` gives the terminal process ownership of the rollout. Putting that URL in the sandbox configuration allows the shared daemon to own the rollout. A TTY-only check misses a live terminal backed by that daemon. Connecting too early also changes the evidence. When SlashVibe initialized the daemon before the terminal, Codex persisted `slashvibe` as the thread originator.

## Clues

- Check the rollout holder and its TTY while the request is open. A running daemon can also coexist with independent CLI sessions.
- A brief blocking relay followed by `hookLane.yielded` with `surface=unknown` leaves the decision in Codex. A cleared relay alone proves no decision.
- An async tool result of `accepted=true` confirms question delivery. Look for the actual answer in a later model request.

## Rules

- Before [CLI discovery](../modules/AgentMonitoring/design/agents/codex.md#discovery) initializes a daemon connection, check that the socket peer already holds a rollout.
- Compare both launch modes in isolated homes with the same local mock. Check the specific thread in `thread/loaded/list` and the process holding its rollout.
- Verify decisions in the tool output and transcript. Verify the file effect for an allowed write. Keep unknown sessions under native approval control.
