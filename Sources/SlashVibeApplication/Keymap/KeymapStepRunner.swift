import Foundation

/// Serial execution of step chains: only one chain runs at a time. When a new chain arrives, the running one is cancelled,
/// and the new one starts after it stops following its current step, so key presses and input from the two chains never interleave.
/// A step that needs Accessibility permission (`KeymapStep.needsAccessibility`) checks it only when it is reached:
/// without the permission the chain stops at that step and logs it, and the steps before it run as usual.
@MainActor
public final class KeymapStepRunner {
    /// Execute one step; returning nil means done, otherwise it is the reason it stopped (this chain ends here).
    public typealias Perform = @MainActor (KeymapStep) async -> String?

    private let perform: Perform
    private let isAccessibilityTrusted: @MainActor () -> Bool
    private let log: @MainActor (String) -> Void
    private var current: Task<Void, Never>?

    public init(perform: @escaping Perform,
                isAccessibilityTrusted: @escaping @MainActor () -> Bool,
                log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.perform = perform
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.log = log
    }

    /// Returns the task for this chain; the caller can await its completion.
    @discardableResult
    public func run(_ steps: [KeymapStep]) -> Task<Void, Never> {
        let previous = current
        previous?.cancel()
        let task = Task { @MainActor [perform, isAccessibilityTrusted, log] in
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
        return task
    }
}
