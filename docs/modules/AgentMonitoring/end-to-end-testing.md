# Agent Monitor end-to-end testing

An end-to-end scenario asks whether a user action in the packaged app reaches the real agent. The agent and app are real, the model is simulated. See [current coverage](#what-is-in-place) before relying on an automated check. The pinned-version track and harnesses without scenarios describe planned coverage only.

Use [the suite guide](../../../Tests/E2E/README.md) to run or add a scenario. For a rule that can be verified without a real agent, choose a [lower test layer](../../architecture/testing.md).

## Why a script drives the real agent

Replay fixtures of real captures go stale with every update of the agent, and re-capturing them is manual and expensive. A scenario drives the official agent instead, so every run produces the truth of the current version and nothing needs re-capturing. The scenario file is the executable definition of the scenario.

## Tracing an answer across the app and the agent

```
Scenario file → mock LLM service → official agent CLI → SlashVibe (relay → ingress → coordinator)
                ↑                                      ↓ the device screen, drawn by the simulated device
                └──── the answer returns, the agent continues ←──── a key press on the device ────┘
```

- **Mock LLM service**: a local HTTP service that answers the agent in its provider's format, from scripted turns, and records every request — for the `claude` CLI the Anthropic Messages format (`POST /v1/messages`, server-sent events), for the `codex` CLI and ChatGPT.app the OpenAI Responses format (`POST /v1/responses`, the same kind of stream), and for OpenCode OpenAI-compatible Chat Completions (`POST /v1/chat/completions`), which is what a custom provider in `opencode.json` uses. A turn is a tool call or a text reply. A tool call carries the agent's real tool name and input, as the agent documents them: the tools differ between agents, so a scenario is written in its agent's own schema rather than through one shared schema. A tool the agent declares as freeform is answered as a `custom_tool_call` rather than a `function_call`: the mock replies in the shape the request declares for that tool. Side requests without tools, such as naming a session, are answered outside the script.
- **The official agent program, by harness**: a harness is one agent program on the machine — the `claude` CLI and the Claude desktop app are two harnesses, because the app embeds its own Claude Code and reads and writes differently ([Desktop agents](#desktop-agents)). The real program runs a complete turn, so the hook frames, the rollout and the session files are the real output of the current version. `AskUserQuestion` exists only in the interactive mode — `-p` offers no such tool — so the CLI runs in a pseudo-terminal, with its first-run dialogs (onboarding, theme, the API key in the environment, trust in the folder) answered in advance inside the sandbox. The `codex` CLI is driven the same way: its first-run answers — the model provider, the model, trust in the folder — are given in advance in the sandbox's `config.toml`, and its approval policy is the CLI's own flag. Those keys and answers are the CLI's own and may move between versions: a run that never reaches the model reports the agent's screen. Target: a pinned version (a stable track) or the latest (a drift-detection track).
- **The device screen is the user's surface**, and the simulated device stands in for it. It runs the screen firmware and receives the same snapshot transactions as a real device, so a scenario answers from the device with key presses. The presses go in through the app's debug input channel: in a Debug build started with `SLASHVIBE_DEBUG_DEVICE_INPUT=stdin`, standard input carries the device's debug keys, one `ScreenInputEventKind` name a line, and each is sent to the current device endpoint as the debug keys are. SlashVibe leaves the keyboard focus alone and opens no home window. ChatGPT.app can take focus when its test window opens. The device window may be covered by other windows or sit on another desktop: under that launch the simulated device's screen keeps running while it is covered, as it otherwise runs only while it is on screen. The Agent Island is a debug surface; driving it by AX automation is optional.
- **One sandbox home** serves the app and the agent: both are started with the sandbox as the home directory (`HOME`, `CFFIXED_USER_HOME`), and every file follows it — the agent's settings and sessions, the app's support directory, the hook socket. The app's preferences cannot follow a home directory: macOS answers `UserDefaults` from the user's real preferences whatever the home says. They get a domain of the run's own instead (`SLASHVIBE_DEBUG_PREFERENCES_DOMAIN`, `com.slashvibe.desktop.e2e`), seeded before the run — onboarding complete, the harness's agent integration consented, the simulated device window on, no account — and deleted after it. One run per machine at a time follows from that: a second run seeds and deletes the same domain. Monitoring then starts with no one at the keyboard, and a run leaves the user's agent configuration, sessions and app settings untouched.

### Three assertion surfaces

| Surface | Asserts | Read from |
|---|---|---|
| A, events | observation and snapshot assertions; a provider format drift turns red, and silent degradation is forbidden | the mock service's request record |
| B, device screen | the focused task, the page, and the intent a key press produces | the app's unified log: `Screen navigation page=… task=…`, `submitted Screen question response` |
| C, terminal state | the agent's transcript shows the answer as the tool result, and the mock service's request log carries it in the next turn — the write-back loop is proven | the transcript under the sandbox, the mock service's request record |

For OpenCode, surface C has no transcript: the agent keeps no session file SlashVibe reads, so the TUI screen and the sandbox's own OpenCode log serve as the failure evidence instead. The app's conclusion is read from its unified log: `completion.upsert session=openCode` when a main turn ends, and `ingress.rejected` when a frame is rejected — a scenario asserts that no rejection is logged while the real plugin runs.

## What is in place

A harness has scenarios when JSON files under `Tests/E2E/scenarios/agent_monitor/<agent>/` name it in their `harness` field. Each file is one scenario with its `id` inside, and `./Scripts/testing/run_e2e.sh --list` prints the ids on the checkout. Every harness is listed all the same, so the plan says what is on the machine and why a harness does not run.

| Harness | Agent | State |
|---|---|---|
| `claude-cli` | Claude | the Claude scenarios below |
| `claude-desktop` | Claude | no scenario; the probe in [Desktop agents](#desktop-agents) decides whether the mock can stand in for its model |
| `codex-cli` | Codex | direct sessions and hook approvals |
| `codex-cli-shared` | Codex | default terminal launch with native approvals and asynchronous answers |
| `codex-desktop` | Codex | [Screen approvals, native questions and handoff](#desktop-agents) in a fresh ChatGPT.app profile |
| `opencode` | OpenCode | the OpenCode scenarios below |

The Claude scenarios cover what a user meets in a Claude Code CLI session: choice questions in their shapes — single, multi-select, skipping and revisiting a question in a group, long text, a second round, a second session — a request cancelled in the terminal, a tool permission request, and leaving plan mode. The Codex CLI scenarios cover plan-mode questions, grouped questions, a second round, a second window and both Screen decisions on a command outside the sandbox. Allow must create the requested file. Both decisions must reach the model and rollout. Run both [direct and shared sessions](../../pitfalls/codex-cli-daemon-ownership.md). On the shared path the native terminal prompt must appear. Exercise a file edit and a decision made in the terminal as well.

For async questions on shared terminals, verify that the mock model receives the answer and the CLI persists it in the exact thread and turn that asked. Cover consecutive questions, two terminals, either surface answering first, and button presses after the turn ends. The desktop suite also runs with the simulator disabled to verify immediate handoff when no Screen is available.

The OpenCode scenarios run the TUI in a pseudo-terminal with the sandbox's background service and cover what a user meets there: a plain turn, a shell approval that holds the blocking relay until the TUI answers, a question answered in the TUI, an interrupted running tool, and a subagent that reports back in the background. The model stands in as a custom provider in the sandbox's `opencode.json`; the plugin files the app installs are loaded by the real service and the real TUI. A turn without a blocking request produces no resolved ancestor chain, so a scenario asserts what the app concluded (`completion.upsert session=openCode`, no `ingress.rejected`) rather than `hookLane.ancestry`, which only a blocking relay's frame carries.

### Desktop agents

The [Codex desktop harness](../../../Tests/E2E/README.md#the-codex-desktop-harness) runs the installed ChatGPT.app with a local Responses provider. The simulated device opens the session. Question scenarios require SlashVibe to observe the question ID and use ChatGPT’s own controls for answers.

- **Screen approval.** Allow and deny on the simulated device must release the blocking hook and return the command output or rejection to the transcript and model.

- **Asynchronous question.** The mock calls `functions.request_user_input_async` and gives the agent work it can interrupt. Acceptance of the tool call says only that the question was posted. A later request must contain the question ID and chosen label together in the user's reply.
- **Native decision.** A synchronous choice must reach the transcript and model. Leave the permission hook unanswered for its full window. ChatGPT must then show its native approval and report the denial to both destinations. ChatGPT.app 26.1212.42035 accepts the scripted synchronous call even when the model's tool list omits it. This covers compatibility with the handler. It does not predict which questions a live model will ask.

Claude.app still needs a probe of its model configuration, session store, `claude://resume` jumps, liveness and GUI hook context.

### What stays manual or semi-automatic

- **Screen submission of desktop question answers** needs its own evidence. The isolated window is known to the driver at launch. A passing native click says nothing about how SlashVibe could identify and answer a pending request in an existing desktop window. See [supported actions](support-status.md#capability-by-agent).
- **Agent Island approvals** require a separate UI check. The Screen scenarios exercise the hook without driving the Island.
- **Approval actions inside a GUI** (the execute button of `exit_plan_mode`): they stay inside the GUI, invisible to any external client, and go to the manual checklist.
- **The hardware track**: what only a real device proves — USB transport (fragmentation, acknowledgement, retransmission, reconnect), firmware update, the TX controller, LED and power, the UAC2 microphone and speaker, and firmware versions other than the one the simulated device is pinned to. It is checked before a release and on a machine with a device attached.
- **Visuals and motion**: onboarding playback geometry, recording overlay glyphs and layout, panel coordinates. They are checked by hand before a release.
- **Live capture from real apps**: the voice-context AX scenarios run on synthetic AX trees (`ScreenContextPipelineTests`); a live capture is not part of the repository.

End-to-end runs do not enter hostless CI. They run on a development machine on demand.

## Running

The run is on demand and by harness. `--harnesses claude-cli,claude-desktop` names the harnesses to test; without it every harness that has a scenario runs, and `--scenarios` narrows those to scenario ids. Before anything runs, the plan is printed: which harnesses will run and what each puts together, and which will not, with the reason — no scenario yet, its program is not installed, or it was not selected. A harness nobody asked for is skipped when it cannot run; one that was asked for is reported at the end, the verdict is `RESULT: INCOMPLETE`, and the run exits with status 2. `--list` prints the plan and exits.

What the run needs on the machine is in the suite's [README](../../../Tests/E2E/README.md). Beyond that a harness needs its agent program, which the plan prints with its version or reports as not installed, and, where it has one, a precondition of the machine: `codex-cli` does not run while the Codex desktop app is open, because the GUI channel would hold every session and the run would prove nothing about a CLI window.

## Related

- Related: [[architecture/testing]]
- Related: [[modules/AgentMonitoring/overview]]
