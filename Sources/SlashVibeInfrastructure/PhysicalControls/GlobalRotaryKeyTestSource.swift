import CoreGraphics
import SlashVibeDomain

@MainActor
public final class GlobalRotaryKeyTestSource: PhysicalControlEventSource {
    public nonisolated let events: AsyncStream<PhysicalControlEvent>
    private let continuation: AsyncStream<PhysicalControlEvent>.Continuation
    private lazy var tap = PassiveKeyEventTap(.keyDown) { [weak self] in self?.handleKeyDown($0) }
    private var keystrokes = Keystrokes()

    public init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    public func activate() { tap.activate() }

    public func deactivate() {
        tap.deactivate()
        keystrokes = Keystrokes()
    }

    deinit { continuation.finish() }

    private func handleKeyDown(_ event: CGEvent) {
        let key = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        guard let kind = keystrokes.turn(
            keyCode: key, flags: event.flags,
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, at: .now
        ) else { return }
        rotaryDebugLog("keyboard rotary event captured: keyCode=\(key), direction=\(kind.rawValue)")
        continuation.yield(PhysicalControlEvent(source: .keyboardRotaryTest, kind: kind))
    }

    struct Keystrokes {
        private var lastEmissionAt: ContinuousClock.Instant?

        mutating func turn(
            keyCode: CGKeyCode, flags: CGEventFlags, isRepeat: Bool, at now: ContinuousClock.Instant
        ) -> PhysicalControlEventKind? {
            guard !isRepeat, flags.contains([.maskControl, .maskAlternate]),
                  flags.intersection([.maskCommand, .maskShift, .maskSecondaryFn]).isEmpty else { return nil }

            let kind: PhysicalControlEventKind
            switch keyCode {
            case 123, 38: kind = .rotaryCounterClockwise // Left arrow or J
            case 124, 40: kind = .rotaryClockwise // Right arrow or K
            default: return nil
            }
            if let lastEmissionAt, now - lastEmissionAt < .milliseconds(220) { return nil }
            lastEmissionAt = now
            return kind
        }
    }
}
