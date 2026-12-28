# Grok Bot

One visible bot corresponds to one read-only desktop session. SlashVibe reads the latest cached turn and can open the bot. It cannot submit answers or approvals. The private formats below were observed on Grok Bot 1.2.3.

## Perception and discovery

Only the running app holds sessions, including those without transcripts. Ignore hidden or removed bots. Use `lastActivityAt`, then `updatedAt`, within the [shared window](../read-layer.md#unified-admission-and-lifecycle). Skip rows with neither.

| Cache observation | Effect |
|---|---|
| Directory missing | End and log tracked sessions. A moved directory looks like an absent installation until the new path is supported. |
| Roster version or structure mismatch | Preserve cards and log once per reason. |
| One unreadable conversation format | Skip only that bot's turn. |

## What the cache can prove

A user message starts a turn keyed by `requestId` or sequence number. Show progress until a reply appears, then the last reply as completion. A bot continuing after its first answer may look finished. No live events identify an executor or prove interruption.

Show an outstanding secret, email confirmation, form or widget as end-of-turn text. Use `grokbot://app/v1/agent?id=` with the bot ID to continue in Grok Bot. The [Screen](../../../Device/links/SV-cdc-display-downlink.md#task-providers) has a bot icon but cannot scroll its Mac conversation remotely.

## Resources

The onboarding agents page and Settings → Agent connections switch reading. It is off on a new install ([persistent state](../../../App/persistent-state.md)). Changes take effect immediately without installing hooks. No quota, viewed or token data is collected.

Read the running host (`com.anysphere.sand`) and `~/Library/Application Support/Grok Bot/sand-client-persistence/*.blob` for `roster.last-roster` v4 and `transcript.replicas.<botId>` v1.
