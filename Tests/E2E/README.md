# End-to-end tests

Scenarios that run the packaged Debug app and a real third-party program against a local mock of its model. Not an Xcode target: they run on demand, on a development machine.

```sh
./Scripts/testing/run_e2e.sh --list   # what would run; the run itself names anything the machine is missing
```

It needs the Debug build with the firmware rendering library, a GUI session, and no SlashVibe device attached. One run at a time per machine: the runs share the preference domain (`com.slashvibe.desktop.e2e`), and each seeds and deletes it, so a second run started while one is in progress leaves neither trustworthy.

- `runner.py` runs one scenario in a sandbox home; `harness/` holds the mocks and the drivers; `scenarios/` holds one scenario per JSON file.
- What is covered, and why it drives the real agent: [Agent Monitor end-to-end testing](../../docs/modules/AgentMonitoring/end-to-end-testing.md).
- Which layer a test belongs to: [Layered testing](../../docs/architecture/testing.md).

## Writing a scenario

A scenario is one JSON file under `scenarios/<domain>/<agent>/`, read by `scenarios/loader.py`.

| Field | Holds |
|---|---|
| `id` | What `--scenarios` selects and the run prints. Keep it unique. |
| `harness` | The harness that runs it: a key of `HARNESSES` in `runner.py`. |
| `summary` | One line on what the scenario checks. |
| `permission_mode` | Optional: the agent CLI's own permission mode. A scenario about approval names it, because which requests reach the app depends on the mode and the default has moved between versions. |
| `mode` | Optional: the agent CLI's own collaboration mode, such as `plan`. A CLI that has no flag for it gets it typed as its slash command before the prompt. |
| `prompt`, `turns` | The session: what the user asks, then what the model does in return, one turn a request. |
| `sessions` | Several sessions in place of `prompt` and `turns`, each with a `name`. |
| `steps` | What the run does, in order. It stops at the first step that fails. |

A turn is `{"type": "tool_call", "name": …, "input": …}` or `{"type": "text", "text": …}`. The tool name and input are the agent's own, as the agent defines them: an object for a function tool, a text for a freeform one.

The loader refuses a field it does not read, and a scenario with `sessions` carries the session fields on each session rather than at the top: a run that lost the field it meant to set would fail later, where the reason cannot be seen.

A step is `{"action": …}` with:

| Action | Does |
|---|---|
| `start_session` | Starts a session; `session` names one of several. |
| `wait_blocking_relay` | Waits until the agent waits on the app: a permission request is open. `count` waits for several. |
| `open_detail` | Sends the device key that opens the focused session until the device is on its detail page. |
| `device_keys` | Sends device keys, one `ScreenInputEventKind` name each: `keys`, with `delay` first and `settle` between them. |
| `terminal_keys` | Types `text` into the agent's terminal; `session` names one of several, `delay` waits first. |
| `wait_log` | Waits for an app log line that holds `contains`; `category` narrows it to one log category. |
| `assert_tool_result` | Waits for the agent to send back a tool result that holds `contains`, a string or several. |
| `assert_transcript` | Waits for the agent's transcript to hold `contains` on a tool result line. |
| `sleep` | Waits `seconds`. |

A failing run keeps the sandbox and prints where: the app's log, each agent's screen as it stood, and `mock-<session>.requests.jsonl`, every request the agent sent its model.

## The Codex CLI harness

The `codex-cli` harness runs the `codex` CLI in a pseudo-terminal against `harness/mock_openai.py`, the OpenAI Responses API. What a scenario has to respect:

- **`~/.codex` must exist before the app starts.** The app defers its hook installation until it does. `prepare_codex_home` creates it with the provider, the model and the project's trust in `config.toml`; the app appends its hooks switch and the trust entries to the same file.
- **`HOME` in the app's spelling, and no `CODEX_HOME`.** Codex keys the hook trust entries by the hooks file's path built from `HOME`, and the app writes them with Foundation's spelling: `/tmp/...` for the resolved `/private/tmp/...` sandbox. With the resolved path, or with `CODEX_HOME` set in any spelling, the CLI stops at "Hooks need review" and calls no hook.
- **Keys only after the TUI is up.** Its first frame shows the composer while the app server behind it is still starting, and keys that arrive then are taken in later, together, as one pasted draft. `switch_mode` waits for the first frame and for the screen to stop drawing, sends the mode's slash command, waits for the TUI to have drawn it, and confirms the mode in the status line.
- **One key after the other.** The TUI takes keys that arrive in one piece as pasted text, and a newline in pasted text submits nothing: text first, a pause (`KEY_GAP`), then Enter.
- **Short request ids.** The app writes a request id to its log truncated to 20 characters, so a `wait_log` on one matches its first 20 characters only.
- **The approval waits on a command that stalls.** A session's surface becomes `cli` a few seconds after discovery, and an `unknown` surface lets an approval through. The approval scenario's first turn runs `exec_command` with `sleep 8`, so the session is a CLI window by the time the next turn asks for approval.
- **A TUI start leaves daemons behind.** A detached app-server daemon and its update loop outlive the TUI and ignore SIGTERM; `stop_detached_processes` ends them in the sandbox's teardown with SIGKILL.
- **The Codex desktop app must be closed.** With it open the GUI channel holds every session by the threads table, and the run would prove nothing about a CLI window; the harness reports that and does not run.

What the CLI itself makes of its terminal — the tool names, the question UI's keys — is the version on the machine's, not the scenario's: a run that never reaches the model reports the agent's screen.
