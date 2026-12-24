import Foundation

/// Serial execution of step chains: only one chain runs at a time. When a new chain arrives, the running one is cancelled,
/// and the new one starts after it stops following its current step, so key presses and input from the two chains never interleave.
/// A step that needs Accessibility permission (`KeymapStep.needsAccessibility`) checks it only when it is reached:
/// without the permission the chain stops at that step and logs it, and the steps before it run as usual.
public actor KeymapStepRunner {
    /// Execute one step; returning nil means done, otherwise it is the reason it stopped (this chain ends here).
    public typealias Perform = @Sendable (KeymapStep) async -> String?

    private let perform: Perform
    private let isAccessibilityTrusted: @Sendable () -> Bool
    private let log: @Sendable (String) -> Void
    private var current: Task<Void, Never>?

    public init(perform: @escaping Perform,
                isAccessibilityTrusted: @escaping @Sendable () -> Bool,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.perform = perform
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.log = log
    }

    /// The synchronous input owner revokes its last submission before starting another one.
    /// Launch here so the first step can proceed even when presentation immediately becomes busy.
    public nonisolated func submit(_ steps: [KeymapStep], replacing previous: Task<Void, Never>?) -> Task<Void, Never> {
        previous?.cancel()
        return Task { await run(steps) }
    }

    /// A superseded input may reach the actor after its replacement.
    func run(_ steps: [KeymapStep]) async {
        guard !Task.isCancelled else { return }
        let previous = current
        previous?.cancel()
        let task = Task {
            // Even a cancelled middle chain must wait for its predecessor to exit.
            await previous?.value
            for (index, step) in steps.enumerated() {
                guard !Task.isCancelled else {
                    log("keymap steps superseded before step \(index + 1)/\(steps.count)")
                    return
                }
                if step.needsAccessibility, !isAccessibilityTrusted() {
                    log("keymap step \(index + 1)/\(steps.count) blocked: needs accessibility")
                    return
                }
                if let reason = await perform(step) {
                    log("keymap step \(index + 1)/\(steps.count) stopped: \(reason)")
                    return
                }
            }
        }
        current = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
