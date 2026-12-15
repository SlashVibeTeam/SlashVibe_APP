# How to integrate an agent

Use these questions to discover what an agent supplies. Document the answers once in its chapter. Follow the linked rule for behavior shared across agents.

## Where the evidence comes from

| Step | Evidence to establish |
|---|---|
| [Hook installation](mechanisms.md#hook-installation) | Which configuration and marker belong to us? How does the agent trust and reach the relay? Which events actually block? |
| [Perception](mechanisms.md#liveness-evidence-source-protocol) | Which desktop or terminal processes can hold each session? What constitutes a restart? Rank channels and declare their reliability. |
| [Discovery](read-layer.md#unified-admission-and-lifecycle) | Which native index supplies the title, directory, surface and target? Document bounds, missing activity and whether an ID can be left. |
| [Record reading](read-layer.md#drift-contract-for-private-contract-resources) | Which fields are essential? What advances activity? Which records reconstruct the latest turn, progress, tools, requests and outcome? |
| [Live events](data-plane.md#hook-lane-declarations) | Which payloads lack identity? Which tools or forms require pairing? When should the native agent decide? |

Validate a live frame before acting on it. Yield before matching requests. Bind tools and batches, establish the sender, then register reply routes before publishing requests. A rejected blocking frame must never strand the caller.

## How events become turns

- **[Reduction](reduction.md#identity-and-ids).** Map the same session, turn, tool and request consistently across live and persisted sources.
- **[Judgment](perception.md#when-work-finishes-fails-or-aborts).** Find authoritative interruption evidence. Verify replay and late outcomes against it.

## What the user can do

- **Presentation.** Which parts of the prompt did the user write? Strip agent wrappers only where proven. Island ordering uses the main turn's actual prompt submission time.
- **[User actions](../support-status.md).** What can each surface offer? Establish a [return target](perception.md#returning-to-the-session-jumpanchor) even if SlashVibe starts late, or state why one cannot be found.
- **[Write-back](reduction.md#how-writeback-works).** Which channel delivers each response? Which source confirms it?

## What runs while enabled

- **[Side channels](system.md#quota-and-usage-observation-side-channel).** Identify quota windows, usage increments, human prompts and viewed evidence.
- **[Start, pause and exit](mechanisms.md#startup-pause-and-exit).** Exercise consent changes, interruption and restart with a real source.

## How to add an agent

1. Work through the questions above with the agent's own files, hooks and processes. Explain unsupported steps. Apply shared rules by cause, including private format drift across both files and databases.
2. Add its profile, [comparison](../agent-matrix.md) and [supported actions](../support-status.md). Keep local exceptions in the profile. Promote a rule when another kind of source can fail the same way.
3. Register one [data plane](data-plane.md#where-an-agent-is-registered). Supply the agent-specific inputs to shared evidence and hook handling.
4. Verify the shared scenarios. Hook samples belong in `Tests/Fixtures/AgentMonitor/conformance/<agent>/` with payloads and contexts. Exemptions require a reason and expire when samples arrive. Cover unique behavior separately. Run `./Scripts/testing/run_tests.sh software`.
