# Architecture

The [module guide](../modules/README.md) explains what users can rely on. These chapters explain how to keep that behavior consistent when a new view, device or provider joins the system.

## Reading order

For a change to an existing feature, take one observable outcome through these steps. For an import or naming question, jump to the relevant chapter.

### Decide who owns the change

1. [State and data flow](state-and-data-flow.md) follows a user action from the owner of a decision to the views that observe it. For example, closing an overlay cannot by itself decide what happens to a recording.
2. [Layer guidance](layer-guidance.md) places the decision, external work and presentation in their respective targets. Use the dependency matrix to check a proposed import.

### Make the behavior observable

3. [Layered testing](testing.md) identifies who would notice the failure and which test should catch it.
4. [Testability](testability.md) explains when that test needs control of an external dependency.

### Keep the design readable

5. [Naming](naming.md) gives each concept one name across layers.
6. [Code comments](code-comments.md) preserve constraints the names alone cannot express.

For the reasons behind these boundaries, read [Mac ownership](../adr/0001-macos-app-as-business-source.md), [host layers](../adr/0003-retain-four-target-layout.md) and [device contracts](../adr/0010-host-device-contract-separation.md).
