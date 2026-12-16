import AppKit
import ApplicationServices
import Foundation
import SlashVibeDomain

/// Uses Accessibility to read the target input field and see what the user changed after pasting (auto-add to dictionary).
///
/// Timing follows OpenWhispr `textEditMonitor` (wait a moment after pasting before reading, then poll) and VoiceInk Auto Learn
/// (observe at most 60 seconds, end when focus leaves, locate the changed segment using 16 characters before and after the paste position as anchors).
/// Read-only, writes no Accessibility attribute; password fields are not read.
public struct AXDictationEditObserver: DictationEditSource {
    static let settleDelay: Duration = .milliseconds(300)
    /// Short, because an edit made after the last reading before Return is lost: a send clears the field before it can be read.
    static let pollInterval: Duration = .milliseconds(150)
    static let observationLimit: Duration = .seconds(60)
    static let anchorLength = 16
    static let maxPastedCharacters = 12_000
    static let maxFieldCharacters = 200_000

    /// The outcome of one watch, for local diagnostics only (it carries no text). `app` is the target app's bundle id, nil
    /// when it cannot be read.
    public enum Outcome: String, Sendable {
        /// A change was read and handed to word extraction.
        case corrected
        /// A change was read when the next delivery started (settled on the last reading) and handed to the word rules.
        case correctedBeforeNextDelivery
        /// The segment was unchanged when the observation ended.
        case unchanged
        /// No Accessibility permission.
        case notTrusted
        /// Focus is not in a readable input field of another app (including password fields and this app's own input fields).
        case noTextField
        /// The just-pasted segment cannot be found in the input field (mostly because the input field does not expose its content through Accessibility).
        case pasteNotFound
        /// Cancelled by the next delivery before the pasted text was found.
        case cancelled
    }

    public init() {}

    public func observeEdits(afterPasting pastedText: String) async -> DictationCorrection? {
        guard !pastedText.isEmpty, pastedText.count <= Self.maxPastedCharacters else { return nil }
        guard AXIsProcessTrusted() else { Self.log(.notTrusted, app: nil); return nil }
        guard let element = Self.focusedExternalElement(), !Self.isSecure(element.element) else {
            Self.log(.noTextField, app: nil)
            return nil
        }
        let app = NSRunningApplication(processIdentifier: element.pid)?.bundleIdentifier
        let (outcome, correction) = await observe(element, pastedText: pastedText)
        Self.log(outcome, app: app)
        return correction
    }

    /// Logged at notice level (the system keeps it), so it can later show why nothing was learned in an app. Only the
    /// outcome and bundle id are logged, never any text.
    static func log(_ outcome: Outcome, app: String?) {
        SlashVibeLog.log("auto-learn observation outcome=\(outcome.rawValue) app=\(app ?? "unknown")",
                         category: .voice, level: .notice)
    }

    private func observe(_ element: FocusedElement, pastedText: String) async -> (Outcome, DictationCorrection?) {
        // Wait for the paste to land in the input field: in some apps AXValue only reflects it after a short while.
        var baseline: Baseline?
        for _ in 0..<4 {
            try? await Task.sleep(for: Self.settleDelay)
            if Task.isCancelled { return (.cancelled, nil) }
            if let value = Self.value(of: element.element), let found = Baseline(field: value, pasted: pastedText,
                                                                              caret: Self.caret(of: element.element)) {
                baseline = found
                break
            }
        }
        guard let baseline else {
            return (.pasteNotFound, nil)
        }

        var watch = Watch(baseline: baseline, pasted: pastedText)
        var settledByNextDelivery = false
        let clock = ContinuousClock(), deadline = clock.now + Self.observationLimit
        while clock.now < deadline {
            try? await Task.sleep(for: Self.pollInterval)
            // The next delivery cancels this watch before it starts: the user usually keeps dictating into the same field, so the
            // earlier correction settles on the last reading instead of being dropped (as VoiceInk Auto Learn does). The last
            // reading precedes the new paste and is at most one polling interval old.
            if Task.isCancelled { settledByNextDelivery = true; break }
            guard Self.isStillFocused(element) else { break }
            guard let value = Self.value(of: element.element), watch.read(value) else { break }
        }
        guard let correction = watch.correction, correction.corrected != correction.original else { return (.unchanged, nil) }
        return (settledByNextDelivery ? .correctedBeforeNextDelivery : .corrected, correction)
    }

    /// The edit as of the last reading in which the pasted segment could still be located.
    struct Watch {
        let baseline: Baseline
        let pasted: String
        /// Nil until a reading has located the segment.
        private(set) var correction: DictationCorrection?

        /// Takes one reading of the field and returns whether to keep watching. A blank reading (the field was sent with
        /// Return and cleared, possibly down to a line break) or one in which the anchors no longer locate the segment (the
        /// field was sent and refilled, or the user edited the context) ends the watch on the last located edit, so a send
        /// right after the edit still learns it, and text that no longer belongs to the paste is never read as its edit.
        mutating func read(_ field: String) -> Bool {
            guard !field.allSatisfy(\.isWhitespace),
                  let located = baseline.correction(of: pasted, in: field) else { return false }
            correction = located
            return true
        }
    }

    // MARK: - Locating

    /// What the input field looks like after the paste, and where the pasted segment sits in it (before and after context).
    struct Baseline {
        let field: String
        let before: String
        let after: String

        /// Prefer the cursor position (after pasting the cursor is at the end of this segment); when the cursor cannot be read, require the segment to appear only once in the input field.
        init?(field: String, pasted: String, caret: Int?) {
            guard field.utf16.count <= AXDictationEditObserver.maxFieldCharacters else { return nil }
            let utf16 = field.utf16
            if let caret, caret >= pasted.utf16.count, caret <= utf16.count {
                let start = utf16.index(utf16.startIndex, offsetBy: caret - pasted.utf16.count)
                let end = utf16.index(utf16.startIndex, offsetBy: caret)
                if let lower = String.Index(start, within: field), let upper = String.Index(end, within: field),
                   field[lower..<upper] == pasted {
                    self.init(field: field, range: lower..<upper)
                    return
                }
            }
            guard let range = field.range(of: pasted),
                  field.range(of: pasted, range: field.index(after: range.lowerBound)..<field.endIndex) == nil else { return nil }
            self.init(field: field, range: range)
        }

        private init(field: String, range: Range<String.Index>) {
            self.field = field
            before = String(field[..<range.lowerBound])
            after = String(field[range.upperBound...])
        }

        /// In the edited input field, take 16 characters of context before and after as anchors to find what the pasted segment looks like now; give up if the anchors are not unique.
        func correctedPastedText(in final: String) -> String? {
            var lower = final.startIndex
            if !before.isEmpty {
                guard let range = Self.uniqueRange(of: String(before.suffix(AXDictationEditObserver.anchorLength)), in: final) else { return nil }
                lower = range.upperBound
            }
            var upper = final.endIndex
            if !after.isEmpty {
                guard let range = Self.uniqueRange(of: String(after.prefix(AXDictationEditObserver.anchorLength)), in: final),
                      range.lowerBound >= lower else { return nil }
                upper = range.lowerBound
            }
            return String(final[lower..<upper])
        }

        /// The edit as the word rules need it. When the recovered span starts or ends inside a Latin word of the edited
        /// field (the user typed letters right against letters that were already there: "C" before the paste, "laude"
        /// typed into it), the glued letters of the untouched context are added to both sides, so the word rules see
        /// "Claude" rather than "laude".
        func correction(of pasted: String, in final: String) -> DictationCorrection? {
            guard let corrected = correctedPastedText(in: final) else { return nil }
            // Only the anchor's characters were checked against the edited field, so no more than those are added.
            let isWord = DictationCorrectionLearner.isLatinWordCharacter, limit = AXDictationEditObserver.anchorLength
            let lead = corrected.first.map(isWord) == true
                ? String(before.reversed().prefix(while: isWord).prefix(limit).reversed()) : ""
            let trail = corrected.last.map(isWord) == true ? String(after.prefix(while: isWord).prefix(limit)) : ""
            return DictationCorrection(original: lead + pasted + trail, corrected: lead + corrected + trail)
        }

        static func uniqueRange(of anchor: String, in text: String) -> Range<String.Index>? {
            guard !anchor.isEmpty, let first = text.range(of: anchor) else { return nil }
            let rest = text.index(after: first.lowerBound)..<text.endIndex
            return text.range(of: anchor, range: rest) == nil ? first : nil
        }
    }

    // MARK: - Accessibility

    struct FocusedElement {
        let element: AXUIElement
        let pid: pid_t
    }

    static func focusedExternalElement() -> FocusedElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return FocusedElement(element: element, pid: pid)
    }

    static func isStillFocused(_ target: FocusedElement) -> Bool {
        guard let current = focusedExternalElement() else { return false }
        return current.pid == target.pid && CFEqual(current.element, target.element)
    }

    static func isSecure(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) == .success else { return false }
        return (value as? String) == (kAXSecureTextFieldSubrole as String)
    }

    static func value(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// Cursor position (UTF-16 offset); with a selection take the end of the selection. Returns nil when it cannot be read.
    static func caret(of element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range.location + range.length
    }
}
