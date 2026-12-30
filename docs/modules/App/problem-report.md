# Problem reports

A user who hits a problem can send SlashVibe's own recent log to support and get a report number to quote. The log on screen is the log that is uploaded, and nothing is sent until the user asks. Builds offer it when `SLASHVIBE_PROBLEM_REPORT` is `YES` ([Config](../../../Config)). It is `YES`: the QAS backend, which every build connects to, serves the endpoint. Before builds move to another backend, check that it does too, or every send fails.

## What the user can rely on

- **What you see is what is sent.** The dialog shows the full report text. The upload carries exactly those bytes, gzip-compressed, plus the description and the version fields listed below. Nothing is read again or added at send time.
- **Nothing is sent on its own.** No upload starts without the user pressing send, a failure is not retried later, and closing the dialog stops the reading and abandons a send in progress. An abandoned send may already have reached the backend.
- **A retry does not file twice.** Sending the same description again reuses the report id. An edited description is a new report, so the new words are not dropped as a duplicate.
- **Signed out works.** The report carries the account only when a token can be had. A signed-out user, a session that cannot be refreshed or a token the backend still refuses after a refresh sends without one.

## Ways in

A bug button in the sidebar's bottom status row, left of the update button (the status panel repeats that row), and a row in Settings, About, Help. Both open one dialog in the main window. A build without problem reports draws neither: each entry takes its action from `ShellRouter.reportBugAction`, which is nil without a model factory, and nothing else reads the switch. Onboarding has no entry.

## The dialog

- A click on the dimmed window does not close it, so typed words are not lost by accident. Esc, the close button and Cancel do.
- While a report is on its way the description cannot be edited, and Esc, the close button and Cancel are unavailable.
- The latest menu navigation request waits for the user to close the report. A browser sign-in result outside Settings opens the account menu first. The draft stays in place and an upload can finish and show its receipt.
- Send waits for the log to be read, and for a description within the limit. It does not require opening the preview.
- The eye button shows the text the upload carries, and the size beside it is the size of that text, not of the compressed file.
- The dialog says how far back the log reaches, or that it could not be read, without naming a cause.
- The account is mentioned to everyone but a signed-out user: while the sign-in cannot be read from the keychain, the report may still carry the account.
- A failure stays in the dialog with the description kept. A refused report offers the support address instead.
- A rate limit that names a wait keeps Send unavailable until the wait is over, then the message goes; editing the description does not shorten it. With no wait named, or a wait of zero, Send stays available. The wait belongs to one opening of the dialog: opened again, it can send, and the backend answers for itself.
- Opening the dialog starts reading a new log. Closing it drops the description.

## What the log holds

Only lines that SlashVibe's own two processes, the app and `slashvibe-device-runtime`, wrote to the macOS system log under the app's own subsystem, `ai.slashvibe.desktop.v2`, running as the current macOS user, in the last 24 hours. The subsystem is matched exactly. A line whose origin cannot be shown this way is left out, and so are the lines that system frameworks write inside these processes under their own subsystems. `debug` lines, which only Debug builds write, are left out: they may quote session titles and commands. The saved log is the whole Mac's, so reading it names the user. A system that does not accept that condition is treated as unable to read the saved log, which is never read without it, and the report covers the current run instead. The current run's log holds the app process's own lines alone and is read without the condition. The app keeps no log file.

The subsystem name stands for a logging rule ([Layer guidance, section 5](../../architecture/layer-guidance.md#5-logging-and-diagnostics-injection)): never user content, third-party text or names. A build may log under the name only if its lines keep to the rule. Earlier builds wrote script output, server messages and device names under `ai.slashvibe.desktop`, so their lines are left out, even when such a build ran between two launches of this one. If a shipped build breaks the rule, rename the subsystem, keeping the `ai.slashvibe.desktop` prefix that the log commands match.

The system log does not authenticate a writer. Another program of the same user that deliberately uses both a process name of ours and this subsystem would be included, though it can only add its own text.

Reading the saved log needs an administrator account. What the report covers depends on what could be read. The header says which scope it is, and so does the `log_scope` field except for `unavailable`, which the backend does not accept:

| Scope | Covers | When |
|---|---|---|
| `last_24h` | Both processes, across restarts | The saved log can be read |
| `current_run` | The running app process alone | The saved log cannot be read, or reads as empty while this run has lines |
| `unavailable` | The header alone; the report can still be sent, with `current_run` in `log_scope` | Neither can be read |

A fallback states its reason in the header: the error's domain and code, or that the saved log was empty. When neither has a line, the report says `last_24h` with no entries. `info` lines live in memory only and are gone after a few minutes, so anything needed to reconstruct a session is logged at `notice` or above.

The header also gives the app version and build, the macOS version, the screen firmware version, the first and last entry times and how many of the oldest entries were dropped to fit the size limits. Only a connected physical Screen's three-part numeric firmware version goes into the header and upload field. If it is missing or unrecognized, the header says `unknown` and the field is omitted.

## Masking

The whole text, header included, is masked before it is shown:

- The home folder becomes `~`, in plain, percent-encoded and escaped spellings and in either Unicode normalization.
- Any other name under `/Users` becomes `<user>`; `/Users/Shared` stays.
- An email address becomes `<email>`. The description is the user's own words and is not masked.

Masking is a second line of defense. It does not remove other content, so a log line that quotes a user or a third party is a bug at the line that writes it.

## Upload contract

`POST /app/v1/problem-reports` on the user origin, `multipart/form-data`. Sign-in is optional: with a `Bearer` token the backend takes the account from it, and the app never names an account in a field.

| Field | Required | Value |
|---|---|---|
| `client_report_id` | yes | UUID. The same value returns the same report number |
| `log` | yes | gzip file, at most 512 KB, at most 4 MB unpacked; no `Content-Encoding` |
| `app_version`, `os_version` | yes | at most 64 characters each |
| `firmware_version` | no | at most 64 characters; absent when unknown |
| `log_scope` | yes | `last_24h` or `current_run`; a report with no readable log sends `current_run`, and its header says `unavailable` and why |
| `description` | no | at most 1000 Unicode code points |

Success is any 2xx answer with a non-empty `report_id`. What the user is told otherwise:

| Answer | Outcome |
|---|---|
| Network failure, 408, a 5xx other than 503, or a 2xx without a readable `report_id` | Can be sent again |
| 429, with `Retry-After` in seconds when present | Too many; wait ([The dialog](#the-dialog)) |
| 503, 400, 413 or any other refusal | Not accepted |

A network failure is not resent without a token because the first request may have arrived. The system log records status or error code, size and scope. The report number goes only to the dialog.
