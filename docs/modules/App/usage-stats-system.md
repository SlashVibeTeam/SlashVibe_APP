# Usage statistics

Monthly totals in `slashvibe.sqlite` answer different questions from the [dictation history](../VoiceInput/dictation-records.md). The dashboard counts completed dictations from history. Speaking speed and the duration in Voice settings come from monthly totals.

## What counts

| Measure | Rule |
|---|---|
| Voice | Each successful push-to-talk session adds one session, speaking time and words in the final polished transcript. Measure capture start to stop intent, falling back to session duration if capture never started. Settlement waits must not reduce words per minute. |
| Words | Count each CJK ideograph, kana or Hangul character once. Count contiguous letters and digits as one word, including internal straight or curly apostrophes. Ignore other punctuation and symbols. Count before aggregation because totals cannot be resegmented. |
| Agent usage | Count only [observed increments](../AgentMonitoring/design/read-layer.md#unified-tick-engine-and-read-scope). Offline gaps stay missing. Book input, output, total tokens and prompts atomically by provider and booking month. |

Monthly totals use `yyyy-MM`. Device token widgets read the same provider totals.

Home refreshes after successful voice and agent writes even when the window is closed. Reopening the dashboard shows the latest available totals without recounting usage. Until the first successful read, usage is unavailable. If a later read fails, Home keeps the last successful totals and retries on the next write.

## Migration framework

The shared database is required. Initialization failure stops startup. Append one transactional migration per schema version, advancing `PRAGMA user_version` on success. Keep applied migrations unchanged. The first migration tolerates existing tables at version zero.

Neither `memory-records.sqlite` nor `voice-usage.sqlite` is backfilled. Legacy `task_stats` tables remain untouched. Prompt counts come from `token_monthly_usage`.
