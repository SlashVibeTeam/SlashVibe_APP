---
name: slashvibe-review
description: Review a change in the SlashVibe App repo as a change to its model of the business — is it still the smallest model that carries the business, and would we see it break — reading the rules from AGENTS.md and docs/ where they live. Use whenever the user asks to review, check or sanity-check a diff, a branch, a pull request, a commit or uncommitted work in this repo, even when they only say "review 一下", "look at this" or "is this OK".
---

# Review a change

This skill is the judgment a review applies. It holds no rules of its own: the rules are in `AGENTS.md` and `docs/`, and a review reads them where they are written, so the repository keeps one copy.

## The invariant

Code is a model of the business. A system stays maintainable while its model stays **the smallest model that carries the business**: nothing in it that the business does not have, and nothing of the business left outside it. Every change moves the model toward that or away from it. A review asks which, and what keeps the answer true once the author is gone. (`AGENTS.md`, "Merge before you add", names the goal.)

The object of the review is the model after the change, not the change. Every special case, flag and copy is reasonable in isolation. To believe that what holds of each part holds of the whole is the fallacy of composition, and it is how a system becomes unmaintainable one reasonable diff at a time. So count what the whole holds afterwards. (`AGENTS.md`, "Right for the part is not right for the whole".)

## Three questions

The first two questions are the two halves of the invariant. The third is what lets it survive its author.

**1. Is it the smallest? Nothing the business does not have.**
Every concept pays its way with a fact of the business: a behavior the product needs, or a rule it protects. One that does not is a second copy of the business that will change on its own — a second representation of one fact, a flag with a single caller, an abstraction drawn from one case, a sibling feature beside one that could widen.
→ `AGENTS.md`, "Priorities": "Minimal feature first", "Merge before you add", "Right for the part is not right for the whole", "Prefer the direct path".

**2. Does it carry the business? Nothing left to memory, nothing invented.**
A rule of the business is carried when the structure holds it: a type, an exhaustive `switch`, a precondition, a check script, a test. A rule that lives in a comment, a convention or a reviewer's memory is a rule the model does not have, and the next change breaks it. Where structure cannot reach, the comment beside the code states the constraint. The model also claims only what it knows: what cannot be read is unknown, never a default.
→ `AGENTS.md`: "Let it crash", "Unknown is not a value"; `docs/architecture/code-comments.md`; `docs/pitfalls/README.md`.

**3. Would we see it break? Nothing hidden.**
The two answers above outlive their author only when a departure from them shows up by itself. So a failure stops what depends on it and names itself where it can be acted on. A decision is checked without reproducing the world. What is shared with another party — the other end of a protocol, data on a user's disk, a third party's output — changes and is checked together with that party. A claim about the world is checked again after a suspension, before it is acted on. And all of it is checked where the user is, not only where the developer is.
→ `AGENTS.md`: "Errors go to whoever can fix them", "Nothing fails silently", "Your machine is not the user's"; `docs/architecture/testability.md`; `docs/architecture/testing.md`; `docs/architecture/layer-guidance.md`, "Concurrency and task lifecycle"; `docs/architecture/naming.md`, "What a Rename Does Not Touch".

## From a smell to a finding

A code smell is evidence, not a finding. It says where to look; the question says what to look for. Name the smell, ask which question it bears on, and confirm that the model really departs from the business there. The remedy is whatever removes that departure, not whatever erases the smell. The names are the ones in Fowler's *Refactoring*; none of them is a rule of this repository.

**Question 1. The model has what the business does not:**
- Duplicated code. One home, but only when the copies change for the same reason. When they change for different reasons, two guarded copies are the smaller model (`docs/architecture/naming.md`, "Code That Must Stay in Two Places").
- Speculative generality: an option, a hook or an abstraction with no caller that needs it today. Remove it; it returns with the case that needs it.
- A flag argument. Two paths, or one wider model if the business has one thing.
- Dead code and pass-through layers. Delete, inline.

**Question 2. The business has what the model does not:**
- Primitive obsession, data clumps. The missing concept becomes a type.
- Type codes standing for a closed set. An enum and an exhaustive `switch`.
- Shotgun surgery, feature envy. The rules move next to the concept they govern.
- Shared mutable state. One type owns the values and their invariant.
- A comment carrying a rule or an ordering. The rule moves into structure.
- A function with several reasons to change. Split by reason, not by length.

**Question 3. A departure would stay hidden:**
- Swallowed errors (`try?`, a catch that goes on) and invented values (`?? 0`). A typed error; unknown as a value.
- Sleeps, clocks, processes and paths inside a decision. The world comes in through `init`.
- A value read before an `await` and used after it. Revalidated after it.
- Tasks and timers without an owner. One owner, and an exit for every state.
- A test of details, or a behavior verified twice. Removed.

The familiar principles are these three questions under other names: DRY and YAGNI are question 1; cohesion, coupling and information hiding are question 2; fail fast, dependency injection and testability are question 3. When two of them pull apart, the invariant decides.

## How to review

1. **Frame the change.** Take the target the user names, or the current branch against `main` plus the uncommitted work. Say in one or two sentences what it does for a user, and classify it: behavior change, refactor, test-only, docs-only, build or script, protocol.
2. **Run what a script decides.** The checks under `Scripts/checks/` (listed in `Scripts/README.md`) build nothing. What they decide is not reviewed by eye. Tests build and take minutes: run the suites of the touched area when the user asks for verification, never two runs at once.
3. **Read what the change requires.** The "Read before you change" table in `AGENTS.md` is the reading list for the touched paths; the tables in `docs/pitfalls/README.md` name the failure modes of that area. Then read the whole files around the diff, because the model is usually changed by what the diff does not show:
   - the test a behavior change owes, or a second test of a behavior already verified;
   - the document or the pitfall that now disagrees with the code;
   - the copy that had to change in step and did not: the other end of a protocol, the other SDK library, the shared vectors;
   - the exemption a rule names. The documents state their own, and an exempted case is not a finding.
4. **Judge** by the three questions. Confirm a finding in the code before reporting it; what could not be confirmed is a question for the author. Open questions are sorted as `AGENTS.md` sorts them: the primary ones go to the author with a recommendation, the secondary ones are settled by the priorities and the choice is stated, the trivial ones are left.

## Report

- **Verdict.** One line: whether the change can land as it is, and what stands in the way.
- **Findings**, most severe first. Each carries, in this order: the effect on a user or on data; the evidence, as file and line; the basis, as the question and the document and section it rests on; the direction of the fix, not a patch. A finding that belongs to lines goes on those lines, as an inline comment.
- **Severity** follows `AGENTS.md`, "Business reality first": the consequence decides. *Blocking* is a reason the change cannot land as it is. *Should fix* is a cost that appears later. *Question* is a decision that is the author's.
- **The model.** What the change added to it and removed from it, in concepts: the count that the fallacy of composition hides.
- **Coverage.** What was read and found clean, and what ran with its outcome. What is missing here is what was not checked.
- **Environment risks**, in the form `AGENTS.md` asks for under "Your machine is not the user's", or "none".
