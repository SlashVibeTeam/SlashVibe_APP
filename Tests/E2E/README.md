# End-to-end tests

Scenarios that run the packaged Debug app and a real third-party program against a local mock of its model. Not an Xcode target: they run on demand, on a development machine.

```sh
./Scripts/testing/run_e2e.sh --list   # what would run; the run itself names anything the machine is missing
```

It needs the Debug build with the firmware rendering library, a GUI session, and no SlashVibe device attached. One run at a time per machine: the runs share the preference domain (`com.slashvibe.desktop.e2e`), and each seeds and deletes it, so a second run started while one is in progress leaves neither trustworthy.

- `runner.py` discovers every harness module under `harness/` that exports `HARNESS` and runs one scenario in a sandbox home; `harness/` holds the mocks and the drivers; `scenarios/` holds one scenario per JSON file.
- What is covered, and why it drives the real agent: [Agent Monitor end-to-end testing](../../docs/modules/AgentMonitoring/end-to-end-testing.md). Each harness module under `harness/` drives one agent program against its local mock and the packaged Debug app, with the simulated device standing in for the screen.
- Which layer a test belongs to: [Layered testing](../../docs/architecture/testing.md).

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
| `simulated_screen` | Defaults to true. Set to false to check native behavior with no simulated device. |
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
| `desktop_click` | Clicks the one visible, enabled button or radio option matching `label` in the test window. Duplicate or missing labels time out. |
| `wait_screen` | Waits for `contains` in the desktop window's visible text or the terminal output with escape sequences stripped. A terminal can draw a line in several pieces. |
| `wait_log` | Waits for an app log line that holds `contains`; `category` narrows it to one log category. |
| `wait_glob` | Waits until a path under the sandbox matches `pattern`. |
| `assert_no_log` | Fails when an app log line holds `contains`; `after_cursor` limits it to the lines that arrived after the previous step. |
| `assert_tool_result` | Waits for the agent to send back a tool result that holds `contains`, a string or several. |
| `assert_request` | Waits for all strings in `contains` in a single Chat Completions message or Responses user text. |
| `assert_transcript` | Waits for the agent's transcript to hold `contains` on a tool result line. |
| `assert_reply` | Check the Codex async `call`, `question` and `answer` in the model request and in the same CLI thread and turn. |
| `wait_completed` | Wait for the CLI rollout to record turn completion. |
| `assert_once` | Check that the active CLI turn has only one answer after input on both surfaces. |
| `assert_expired` | Check that late keys neither deliver an answer nor start a second turn. |
| `sleep` | Waits `seconds`. |

A failing run keeps the sandbox and prints where: the app's log, each agent's screen as it stood, and `mock-<session>.requests.jsonl`, every request the agent sent its model.

The app's preferences go to one domain of a fixed name, so only one end-to-end run can be active: a second `run_e2e.sh` refuses to start while another is running. A second checkout names a domain of its own with `SLASHVIBE_E2E_PREFERENCES_DOMAIN=<domain>`; the run prints which domain it uses, and two runs with different domains do not interfere. A sandbox left under `/tmp/sv-e2e-*` names a run that was killed; when it ran the OpenCode harness, the background service it started still runs, and `HOME=<sandbox> opencode service stop` stops it.

## The Codex desktop harness

```sh
./Scripts/testing/run_e2e.sh --harnesses codex-desktop
```

Run in a logged-in macOS GUI session. Each scenario opens the installed ChatGPT.app with its own temporary home and Electron profile. The window may take focus. The test process keeps rendering when macOS covers the window so that the first-run page can load. The driver skips the preference picker, checks for the local mock provider before sending the prompt and closes its own process on teardown. It uses a pipe inherited by the test process. No Accessibility grant or model account is needed. Leave the test window alone during a run.

Tested with ChatGPT.app 26.1212.42035 and English controls. A changed label or onboarding page can stop the run. Use `--keep` to retain the profile, `desktop.log`, SlashVibe logs and model requests after success. The test window still closes.

The simulated device approves and denies commands through the hook. The offline case disables the simulator and requires the native prompt without waiting for the deadline. Unplug physical hardware before running it. The native handoff case waits out the full 60-second window before denying in ChatGPT. Question answers use ChatGPT controls. See [desktop coverage](../../docs/modules/AgentMonitoring/end-to-end-testing.md#desktop-agents) before interpreting a pass as evidence of Screen write-back.

### Optional macOS Accessibility check

Install the probe once with `./Scripts/testing/install_screen_probe.sh`. Enable `~/Applications/SlashVibe Screen Probe.app` in System Settings → Privacy & Security → Accessibility. Run the following in a Mac terminal.

```sh
SLASHVIBE_E2E_DESKTOP_AX=1 ./Scripts/testing/run_e2e.sh --harnesses codex-desktop
```

The driver requests the full Electron accessibility tree at launch and sets up the test session over its private pipe. A normally launched window may expose only the window frame until accessibility is activated. The probe uses macOS AXPress for the fixture choices and decisions. It checks the test process, profile, mock provider, prompt and unique control. A failed press stops the case. This test has the process ID from launch and does not prove that a normal desktop session can be identified. The helper is separate from the shipped app.

The installer reuses an unchanged build. The default ad-hoc signature may require a fresh grant after a rebuild. Set `SIGNING_IDENTITY` to choose a local signing identity. To remove the tool, revoke its Accessibility access and delete the app from your Applications folder.

## The Codex CLI harness

The `codex-cli` harness runs the `codex` CLI in a pseudo-terminal against `harness/mock_openai.py`, the OpenAI Responses API. What a scenario has to respect:

- **`~/.codex` must exist before the app starts.** The app defers its hook installation until it does. `prepare_codex_home` creates it with the provider, the model and the project's trust in `config.toml`; the app appends its hooks switch and the trust entries to the same file.
- **`HOME` in the app's spelling, and no `CODEX_HOME`.** Codex keys the hook trust entries by the hooks file's path built from `HOME`, and the app writes them with Foundation's spelling: `/tmp/...` for the resolved `/private/tmp/...` sandbox. With the resolved path, or with `CODEX_HOME` set in any spelling, the CLI stops at "Hooks need review" and calls no hook.
- **Keys only after the TUI is up.** Its first frame shows the composer while the app server behind it is still starting, and keys that arrive then are taken in later, together, as one pasted draft. `switch_mode` waits for the first frame and for the screen to stop drawing, sends the mode's slash command, waits for the TUI to have drawn it, and confirms the mode in the status line.
- **One key after the other.** The TUI takes keys that arrive in one piece as pasted text, and a newline in pasted text submits nothing: text first, a pause (`KEY_GAP`), then Enter.
- **Short request ids.** The app writes a request id to its log truncated to 20 characters, so a `wait_log` on one matches its first 20 characters only.
- **Test [both approval paths](../../docs/pitfalls/codex-cli-daemon-ownership.md).** A direct session passes the mock URL with `-c`. Give discovery time before the permission hook. Run `./Scripts/testing/run_e2e.sh --harnesses codex-cli-shared` for default launches. Sessions sharing a sandbox use distinct opening prompts and a single local provider URL. The URL goes in the configuration so Codex can use the shared daemon. The sandbox disables startup update checks so an update dialog cannot intercept commands in the second terminal. Wait for both the terminal prompt and native subscription before pressing a device key.
- **Async questions** use a model name from the CLI’s bundled catalog that advertises the async tool. The local mock supplies the responses. A scripted sleep represents work continuing after the question. Each reply must reach the model and the original turn in the CLI rollout. The suite covers either surface answering first, two simultaneous sessions, consecutive questions and late input after completion.
- **A TUI start leaves daemons behind.** A detached app-server daemon and its update loop outlive the TUI and ignore SIGTERM; `stop_detached_processes` ends them in the sandbox's teardown with SIGKILL.
- **Close ChatGPT for the direct `codex-cli` suite.** The GUI can admit a session despite broken terminal detection. The shared suite can run with ChatGPT open because it also requires a native approval in the TUI and a live daemon subscription.

What the CLI itself makes of its terminal — the tool names, the question UI's keys — is the version on the machine's, not the scenario's: a run that never reaches the model reports the agent's screen.
