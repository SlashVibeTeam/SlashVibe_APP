# End-to-end tests

Scenarios that run the packaged Debug app and a real third-party program against a local mock of its model. Not an Xcode target: they run on demand, on a development machine.

```sh
./Scripts/testing/run_e2e.sh --list   # what would run; the run itself names anything the machine is missing
```

It needs the Debug build with the firmware rendering library and a GUI session. Disconnect physical devices unless the harness explicitly isolates them. One run at a time per machine: the runs share the preference domain (`com.slashvibe.desktop.e2e`), and each seeds and deletes it, so a second run started while one is in progress leaves neither trustworthy.

- `runner.py` discovers every harness module under `harness/` that exports `HARNESS` and runs one scenario in a sandbox home; `harness/` holds the mocks and the drivers; `scenarios/` holds one scenario per JSON file.
- What is covered, and why it drives the real agent: [Agent Monitor end-to-end testing](../../docs/modules/AgentMonitoring/end-to-end-testing.md). Each harness module under `harness/` drives one agent program against its local mock and the packaged Debug app, with the simulated device standing in for the screen.
- Which layer a test belongs to: [Layered testing](../../docs/architecture/testing.md).

## Codex Desktop Waiting

Use a packaged Debug build with the screen library. Set `SLASHVIBE_E2E_APP` to the absolute path of a specific SlashVibe.app to override `dist/SlashVibe.app`. The two Codex Desktop harnesses use a temporary home, an isolated preferences domain, a loopback Responses provider and the firmware simulator. Their test processes cannot open the USB serial device.

| Command | What it proves |
|---|---|
| `./Scripts/testing/run_e2e.sh --harnesses codex-desktop-server` | Automated. Starts the real app-server from the ChatGPT.app bundle, with no desktop IPC listener. The simulated Screen sends Beta or the pair A and C to the local model. An unchecked submission must never escape. A selection left unsubmitted times out after 30 seconds. With the simulator off, the tool proceeds immediately. Both non-answer cases require only the original acceptance. |
| `SLASHVIBE_E2E_CODEX_DESKTOP=1 ./Scripts/testing/run_e2e.sh --harnesses codex-desktop` | Semi-automatic. Starts the actual desktop application. A single choice must deliver Beta. The four-option case must deliver A and C together only after Done. Both the issuing turn's rollout and the local model must contain that answer. |

For the GUI run, use a dedicated macOS test account with ChatGPT and Codex Desktop closed. For each new isolated window, open the printed temporary work folder and send the printed prompt once within 120 seconds. Leave the question to the simulated screen. Do not sign in or use a personal conversation. The runner never sends a system-wide key or opens a global deep link. It refuses to attach to a running desktop. If the app cannot use the local provider, the run fails with its sandbox logs.

Use `--scenarios codex-desktop-choice-multi` to run just the multiselect case. A mistyped or mismatched selector exits with code 2. An explicitly requested GUI run without its prerequisites is incomplete. A missing reply during a running GUI case is a failure. The server-only case gives no evidence of successful GUI writeback.

## Adding a harness

A harness is one module under `harness/` that exports `HARNESS`, an `AgentHarness` from `harness/agent_harness.py`. `runner.py` finds every such module when it starts, so a new harness adds its module and its scenario files and edits nothing else.

- The module names the harness (`name`), the agent program it drives, what the app installs into the sandbox for it (`installed`), where its transcript is, and what starts a session (`start`, called with the sandbox and the session's `SessionSpec`).
- Its scenarios are JSON files whose `harness` field is that name ([Writing a scenario](#writing-a-scenario)). The run lists them under the harness. A harness with no scenario is listed with its `why_no_scenario` and starts nothing.
- A harness module takes what it shares from `app.py`, `agent_process.py`, `agent_harness.py` or a mock, and imports no other harness module. A ScriptTest, `Tests/ScriptTests/test_run_e2e.py`, holds this.
- Two modules with one `name`, or a scenario that names no module, stop the run before anything starts.

## Writing a scenario

A scenario is one JSON file under `scenarios/<domain>/<agent>/`, read by `scenarios/loader.py`.

| Field | Holds |
|---|---|
| `id` | What `--scenarios` selects and the run prints. Keep it unique. |
| `harness` | The harness that runs it: the `name` of a `HARNESS` exported under `harness/`. |
| `summary` | One line on what the scenario checks. |
| `permission_mode` | Optional: the agent CLI's own permission mode. A scenario about approval names it, because which requests reach the app depends on the mode and the default has moved between versions. |
| `mode` | Optional: the agent CLI's own collaboration mode, such as `plan`. A CLI that has no flag for it gets it typed as its slash command before the prompt. |
| `prompt`, `turns` | The session: what the user asks, then what the model does in return, one turn a request. |
| `sub_scripts` | Optional: one `prompt` and `turns` pair for each subagent conversation the agent runs on its own (OpenCode prefixes the prompt it sends a subagent, which the mock matches). |
| `sessions` | Several sessions in place of `prompt` and `turns`, each with a `name`. |
| `files` | Optional: files to write into the sandbox working directory before the agents start, as `relative/path: content`. |
| `steps` | What the run does, in order. It stops at the first step that fails. |

A turn is `{"type": "tool_call", "name": …, "input": …}` or `{"type": "text", "text": …}`. The tool name and input are the agent's own, as the agent defines them: an object for a function tool, a text for a freeform one.

The loader refuses a field it does not read, and a scenario with `sessions` carries the session fields on each session rather than at the top: a run that lost the field it meant to set would fail later, where the reason cannot be seen.

A step is `{"action": …}` with:

| Action | Does |
|---|---|
| `start_session` | Starts a session; `session` names one of several. |
| `wait_blocking_relay` | Waits until the agent waits on the app: a permission request is open. `count` waits for several. |
| `wait_no_blocking_relay` | Waits until no blocking relay of the sandbox is alive: the pending request ended, from either side. |
| `open_detail` | Sends the device key that opens the focused session until the device is on its detail page. |
| `device_keys` | Sends device keys, one `ScreenInputEventKind` name each: `keys`, with `delay` first and `settle` between them. |
| `terminal_keys` | Types `text` into the agent's terminal; `session` names one of several, `delay` waits first. |
| `wait_screen` | Waits until the agent's terminal output, with escape sequences stripped, holds `contains`. The output is text, not the laid-out screen: a string a TUI draws in separate cursor-addressed pieces, such as a key hint, appears as its pieces rather than as the visible line. |
| `wait_log` | Waits for an app log line that holds `contains`; `category` narrows it to one log category. |
| `wait_glob` | Waits until a path under the sandbox matches `pattern`. |
| `assert_no_log` | Fails when an app log line holds `contains`; `after_cursor` limits it to the lines that arrived after the previous step. |
| `assert_agent_reply` | For Codex Desktop, verify the original question and turn in both the rollout and model input. Set `answers` to the exact selected labels or `acceptance_only` to true for a pass-through. The bundled server checks `hook_duration_ms` against its actual hook completion event. Use `"simulator": false` for the isolated no-device case. |
| `assert_tool_result` | Waits for the agent to send back a tool result that holds `contains`, a string or several. |
| `assert_request` | Waits until some message of the session's model requests holds `contains`: a tool result, a user message such as a background subagent's report, or the assistant's own turn. |
| `assert_transcript` | Waits for the agent's transcript to hold `contains` on a tool result line. |
| `sleep` | Waits `seconds`. |

A failing run keeps the sandbox and prints where: the app's log, each agent's screen as it stood, and `mock-<session>.requests.jsonl`, every request the agent sent its model.

The app's preferences go to one domain of a fixed name, so only one end-to-end run can be active: a second `run_e2e.sh` refuses to start while another is running. A second checkout names a domain of its own with `SLASHVIBE_E2E_PREFERENCES_DOMAIN=<domain>`; the run prints which domain it uses, and two runs with different domains do not interfere. A sandbox left under `/tmp/sv-e2e-*` names a run that was killed; when it ran the OpenCode harness, the background service it started still runs, and `HOME=<sandbox> opencode service stop` stops it.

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
