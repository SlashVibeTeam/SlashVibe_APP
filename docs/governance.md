# Documentation rules

A document answers one question and reads on its own. This page says what may enter `docs/`, which kind of document to write, how long it may be, and what checks it.

## Principles

1. **Lead with the behavior that must survive a rewrite.** State who acts, what they observe, what data survives, and where the rule stops applying. Keep exceptions beside the rule.
2. **Give each fact one owner.** An overview explains the outcome and links to the exact rule. An ADR preserves the choice, alternatives and trade-offs. Code carries implementation and tests exercise behavior.
3. **Keep details that constrain a change.** External formats, compatibility, persisted data, permissions and non-obvious ordering can be essential. Drop class inventories, call traces and counts recoverable from code. A behavior-preserving refactor should rarely require a prose change.
4. **Let readers stop early.** Start each page and section with its conclusion. Give enough context to arrive from search, then link by task. Use a table for branching behavior. Split by question, not by file in Sources.
5. **Describe the shipped model.** A change updates its contract alongside code. Proposals belong in issues or draft PRs. When one side of a contract is missing, identify the gap in the opening paragraph and distinguish it from available behavior.

## Organizing a chapter

Start with one task and the outcome the reader should be able to predict. Introduce the actors before their interactions. Follow the ordinary path once, then explain each exception at the decision it changes. For example, explain when a turn ends before describing a late interruption that corrects its outcome.

Keep sibling headings at the same level of detail. A short exception can be a row in a table. Give it a section only when the reader needs a separate explanation. A directory guide chooses a path, an overview teaches the model, and a reference supplies exact values on demand. Link to the next question where it arises.

## When to write a pitfall

Keep expected behavior in the module guide, local constraints beside the code and regression coverage in [tests](architecture/testing.md#why-a-test-exists). A `.bug(id:)` can stand on its own.

Give a failure its own page only when all three conditions hold.

1. A non-obvious platform behavior, external contract or runtime condition explains the symptom.
2. Another change could realistically encounter the same cause.
3. The page adds a way to reproduce or distinguish the failure that the code, tests and module guide do not already give the reader.

Search the [symptom index](pitfalls/README.md) first. Extend an entry for the same cause. Link to the owner of the prevention rule. When the cause no longer applies or its diagnosis fits in the owning guide, move any useful clues there, remove the page and update the index and incoming links. Git keeps the history.

## Decision lifetime

Only records directly under `adr/` govern current work. A different implementation of the same decision leaves the decision active. Update stale examples and keep the rationale.

When a decision loses its premise or is superseded, move it to `adr/archive/` only if the trade-off still explains a risk or a choice someone might repeat. Preserve its four-digit filename number and original reasoning. Immediately below the title write `> Archived — <reason>` and link the successor if one exists. Index it in the archive and redirect current readers to the active contract. Retired records retain their historical meaning. Only the ADR index links from current docs to the archive index. Archive pages can cite active and historical records. Other obsolete material lives in Git.

## Kinds of document

The kinds follow [Diátaxis](https://diataxis.fr). The page-alone rule follows Mark Baker's *Every Page Is Page One*. Conclusion first follows Barbara Minto's *Pyramid Principle*.

The path determines the default kind. A document under `docs/architecture/` or `docs/modules/` is an explanation unless it is `overview.md`, or declares `kind: reference`.

| Kind | The reader's question | Where | Budget |
|---|---|---|---|
| `index` | Where do I start, and in what order? | `README.md` in `docs/` and in each folder | 100 lines |
| `overview` | What does this module own, and what is its contract? | `overview.md` under `docs/architecture/` or `docs/modules/` | 120 lines |
| `explanation` | How does it work, and why this way? | any other document under `docs/architecture/`, `docs/modules/` | 180 lines |
| `reference` | What exactly is the contract? | protocol and format documents, declared with `kind: reference` | none; tables first |
| `adr` | Why this choice over the alternatives? | `docs/adr/` (active) or `docs/adr/archive/` (historical) | 100 lines |
| `pitfall` | What went wrong, and how is it avoided? | `docs/pitfalls/` | 80 lines |

A budget counts non-blank lines outside the front matter and code blocks. A reference records precision another party depends on, such as wire formats, persisted fields, compatibility or an exact behavior matrix. Internal inventories do not qualify.

An overview should let the reader predict outcomes before opening code. Include state changes, failure and recovery where they affect the user. Verify each exception against the owning contract and tests when trimming a page.

How-to content — building, releasing, contributing — lives in `Scripts/README.md` and `CONTRIBUTING.md`, outside these rules.

### Front matter

There is none to maintain. The kind is derived from the path (table above). The only field a document may declare is `kind: reference`; no other field is read, and the ADR directory determines whether a decision is active.

### Skeleton

Each kind keeps its section headings, in this order:

- `adr`: Start the title with the four-digit filename number. Use Context, Decision, Consequences.
- `pitfall`: Symptom, Root cause, Clues, Rules.
- `index`: a reading-order section.
- `overview.md`: Responsibilities, Core Contract.

The pitfall headings may be in Chinese with the same meaning (`症状` / `根因` / `判断线索` / `规避规则`). A skeleton heading may carry a qualifier in parentheses after its name.

Other documents choose their own sections, each led by its conclusion. A document past 120 lines with six or more sections and no subsections reads as flat; add a level instead of another section.

## Linking and checking a chapter

- Summarize a rule only to orient the reader. Link to its owner for the exact values and exceptions.
- In prose, link with a relative Markdown link. In `## Related`, the last section, a wikilink is fine.
- A link resolves: the file exists and the anchor names a heading of it.

### Checks

Run `./Scripts/checks/check_docs.sh` to check budgets, structure, internal links, ADR numbers, archive notices and the reading boundary. Findings fail the test pre-check. Use `--report` for diagnostics. Review the meaning of rules and exceptions against code and tests.
