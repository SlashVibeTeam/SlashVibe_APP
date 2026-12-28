import CoreGraphics
import SlashVibeDomain

@MainActor
public final class GlobalRightCommandPushToTalkSource: PhysicalControlEventSource {
    public nonisolated let events: AsyncStream<PhysicalControlEvent>
    private let continuation: AsyncStream<PhysicalControlEvent>.Continuation
    private lazy var tap = PassiveKeyEventTap(.flagsChanged) { [weak self] in self?.handleFlagsChanged($0) }
    private var presses = Presses()
    private var isPaused = false

    public init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    public func activate() { tap.activate() }

    public func setPaused(_ paused: Bool) { isPaused = paused }

    public func deactivate() {
        tap.deactivate()
        presses = Presses()
    }

    deinit { continuation.finish() }

    func handleFlagsChanged(_ event: CGEvent) {
        guard event.getIntegerValueField(.eventSourceUserData) != SyntheticInputMarker.value else { return }
        let key = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        // Track both edges during shortcut recording so resuming with the key held cannot start dictation.
        guard presses.beganRightCommand(key: key, flags: event.flags) else { return }
        guard !isPaused else {
            SlashVibeLog.log("right command press ignored: recording a shortcut", category: .hardware)
            return
        }
        continuation.yield(PhysicalControlEvent(source: .globalRightCommandKey, kind: .toggleDictation))
    }

    struct Presses {
        private var rightDown = false
        private var leftDown = false

        mutating func beganRightCommand(key: CGKeyCode, flags: CGEventFlags) -> Bool {
            let down = flags.contains(.maskCommand)
            guard key == 54 || key == 55 else { return false }
            // The flags describe both Command keys. Once neither is down, both
            // edges are released, even if another modifier is still held.
            guard down else {
                leftDown = false
                rightDown = false
                return false
            }
            if key == 55 {
                leftDown = true
                return false
            }
            guard !leftDown, !rightDown else { return false }
            rightDown = true
            return flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]).isEmpty
        }
    }
}
