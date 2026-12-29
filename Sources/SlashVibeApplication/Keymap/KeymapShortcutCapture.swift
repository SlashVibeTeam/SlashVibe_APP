import Foundation

/// What the shortcut recorder makes of the keys pressed while it is open.
/// A key with or without held modifiers is captured on its key down. A modifier key pressed and released on its own,
/// with no other key in between, is captured as that side's lone modifier (`left_cmd`).
/// Two modifiers pressed together and released without a key (fn counting as one), Caps Lock and fn are reported
/// unsupported rather than ignored.
public struct KeymapShortcutCapture: Sendable {
    public enum Input: Sendable {
        /// A non-modifier key went down with these modifiers held.
        case keyDown(keyCode: UInt16, modifiers: Set<KeymapShortcut.Modifier>)
        /// A modifier key changed; `held` is the set of modifiers down after the change, `fnDown` whether fn is down after it.
        case modifiersChanged(keyCode: UInt16, held: Set<KeymapShortcut.Modifier>, fnDown: Bool = false)
        /// A key that cannot be recorded went down (a volume key, a shortcut left to macOS): the modifiers held for it are
        /// no lone press and no unfinished chord.
        case otherKey
    }

    public enum Outcome: Equatable, Sendable {
        /// Nothing to show yet: a modifier is still down, or the change completes nothing.
        case pending
        case captured(KeymapShortcut)
        case unsupported
    }

    /// The modifier key that went down first from an empty state, while no key or second modifier has joined it.
    private var loneCandidate: UInt16?
    /// More than one modifier key was down at once with no key pressed since.
    private var chordWithoutKey = false
    private var held: Set<KeymapShortcut.Modifier> = []
    /// A key went down while fn was held (fn+F5, fn+arrow): its release completes that shortcut, not a lone fn press.
    private var fnJoined = false

    /// Caps Lock reports one flags change per press, so its single event is the whole press.
    static let capsLockKeyCode: UInt16 = 57

    public init() {}

    public mutating func handle(_ input: Input) -> Outcome {
        switch input {
        case .keyDown(let keyCode, let modifiers):
            loneCandidate = nil
            chordWithoutKey = false
            fnJoined = true
            return KeymapShortcut(keyCode: keyCode, modifiers: modifiers).map(Outcome.captured) ?? .unsupported
        case .otherKey:
            loneCandidate = nil
            chordWithoutKey = false
            fnJoined = true
            return .pending
        case .modifiersChanged(let keyCode, let now, let fnDown):
            let before = held
            held = now
            guard let key = KeymapShortcut.modifierKeys[keyCode] else {
                // fn joining a held modifier: no longer a lone press.
                if fnDown, loneCandidate != nil {
                    loneCandidate = nil
                    chordWithoutKey = true
                }
                return flagOnlyKey(keyCode, fnDown: fnDown)
            }
            // Only a press starts a chord: releasing the modifiers of a captured shortcut one by one is part of that shortcut.
            let pressed = now.count > before.count
            // The other side of a held modifier, a second modifier, or a modifier with fn held: no longer a lone press.
            if let candidate = loneCandidate, candidate != keyCode {
                loneCandidate = nil
                chordWithoutKey = true
            }
            if fnDown, pressed {
                loneCandidate = nil
                chordWithoutKey = true
            }
            if before.isEmpty, now == [key.modifier], !fnDown {
                loneCandidate = keyCode
                return .pending
            }
            if now.count > 1 {
                loneCandidate = nil
                if pressed { chordWithoutKey = true }
                return .pending
            }
            guard now.isEmpty else { return .pending }
            defer {
                loneCandidate = nil
                chordWithoutKey = false
            }
            if chordWithoutKey { return .unsupported }
            if loneCandidate == keyCode, let shortcut = KeymapShortcut(keyCode: keyCode, modifiers: []) {
                return .captured(shortcut)
            }
            return .pending
        }
    }

    /// fn, Caps Lock and other keys that only change flags cannot be sent as a lone key: their press alone is unsupported.
    /// fn held for a function or arrow key is not: the key down in between makes its release part of that shortcut.
    private mutating func flagOnlyKey(_ keyCode: UInt16, fnDown: Bool) -> Outcome {
        if keyCode == Self.capsLockKeyCode { return .unsupported }
        if fnDown {
            fnJoined = false
            return .pending
        }
        defer { fnJoined = false }
        return fnJoined ? .pending : .unsupported
    }
}
