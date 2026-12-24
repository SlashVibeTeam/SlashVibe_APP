import AppKit
import ApplicationServices
import Foundation
import SlashVibeDeviceProtocols
import os
import SlashVibeDomain

private func debugLog(_ message: String) {
    SlashVibeLog.log(message, category: .voice)
}

public enum FocusedTextTranscriptPublisherError: LocalizedError {
    case accessibilityPermissionRequired
    case noFocusedInputTarget
    case insertionFailed

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionRequired:
            return "Transcript ready, but SlashVibe still lacks Accessibility access. Enable it in System Settings, then fully quit and reopen the app once."
        case .noFocusedInputTarget:
            return "Transcript ready, but no editable text field is focused."
        case .insertionFailed:
            return "Transcript ready, but insertion into the focused app failed."
        }
    }
}

/// Capture is published under one lock. AppKit activation, pasteboard mutation
/// and final delivery stay together on the main actor.
public final class FocusedTextTranscriptPublisher: TranscriptPublishPort {
    private static let pasteKeyCode: CGKeyCode = 9
    private static let activationSettlingDelay: Duration = .milliseconds(80)
    private static let restoredFocusSettlingDelay: Duration = .milliseconds(40)
    /// Minimum stable wait after Cmd+V is sent and before AX landing confirmation starts; it is not a consumption receipt.
    /// Without an AX probe this fixed delay must not be taken as consumed; the transcription must stay on the clipboard.
    private static let pasteConsumptionDelay: Duration = .milliseconds(60)
    /// Upper limit for paste landing confirmation: if the target App reads the clipboard later than this window (e.g. a busy Electron app), recovery is abandoned and
    /// the transcription is kept. The old content is restored only after consumption is confirmed within the window, so the target App does not paste the old clipboard.
    private static let pasteConsumptionConfirmationWindow: Duration = .milliseconds(800)
    private static let pasteConsumptionPollInterval: Duration = .milliseconds(40)
    /// nspasteboard.org transient convention (http://nspasteboard.org): writes carrying this marker should not be recorded by
    /// clipboard history tools (observed: macOS 26 focused clipboard history honors it). Both the transcription write and the restore write after paste
    /// carry it: the transcription stays out of history, and the restore is not treated as a new copy (old content timestamp/order unchanged).
    /// The target App's paste reads the string type and is unaffected by the extra marker.
    static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private let pasteboard: @MainActor @Sendable () -> NSPasteboard
    private let clipboardWriter: (@MainActor @Sendable (String) -> Bool)?
    private let applicationTracker: FrontmostApplicationTracker
    /// Test-only seam: when set, replaces the real external paste path. Production leaves this nil.
    private let externalDelivery: (@Sendable (String) async -> TranscriptDeliveryOutcome)?
    /// Test-only seam: when non-nil, replaces `AccessibilityPermissionManager.isTrusted()`.
    private let accessibilityTrustOverride: Bool?
    /// Replaces the external paste after clipboard preparation in tests.
    private let pastePerformer: (@Sendable (_ text: String, _ processIdentifier: pid_t?) async -> Bool)?
    /// Test-only seam: when non-nil, replaces AX paste-consumption confirmation.
    private let pasteConsumptionConfirmationOverride: Bool?
    /// Whether the transcription stays on the clipboard after a successful paste (and enters clipboard history). Default false: after confirmed paste consumption the
    /// original clipboard is restored; when it cannot be confirmed the transcription is still kept, prioritizing correct delivery. The composition root injects the settings read.
    private let keepsTranscriptInClipboardHistory: @Sendable () -> Bool

    /// Even two clipboard-only recordings with no known focus are distinct.
    private struct Destination: Sendable, Equatable {
        let generation: UInt64
        let target: CapturedFocusTarget?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.generation == rhs.generation && lhs.target === rhs.target
        }
    }

    private struct CaptureState: Sendable {
        var deliverySuppressed = false
        var preview = false
        var generation: UInt64 = 0
        var source: CapturedSourceApplication?
        var publication: Task<TranscriptDeliveryOutcome, Never>?
        var axActivationRequestedPids: Set<pid_t> = []

        var destination: Destination? {
            guard !deliverySuppressed, !preview else { return nil }
            return Destination(generation: generation, target: source?.target)
        }

        mutating func reset(preview: Bool) -> UInt64 {
            generation &+= 1
            self.preview = preview
            source = nil
            publication = nil
            return generation
        }
    }

    private let capture = OSAllocatedUnfairLock(initialState: CaptureState())
    private let accessibility = TranscriptAccessibility()

    public init(
        applicationTracker: FrontmostApplicationTracker,
        externalDelivery: (@Sendable (String) async -> TranscriptDeliveryOutcome)? = nil,
        accessibilityTrustOverride: Bool? = nil,
        pastePerformer: (@Sendable (_ text: String, _ processIdentifier: pid_t?) async -> Bool)? = nil,
        pasteConsumptionConfirmationOverride: Bool? = nil,
        keepsTranscriptInClipboardHistory: @escaping @Sendable () -> Bool = { false },
        pasteboard: @escaping @MainActor @Sendable () -> NSPasteboard = { .general },
        clipboardWriter: (@MainActor @Sendable (String) -> Bool)? = nil
    ) {
        self.pasteboard = pasteboard
        self.clipboardWriter = clipboardWriter
        self.applicationTracker = applicationTracker
        self.externalDelivery = externalDelivery
        self.accessibilityTrustOverride = accessibilityTrustOverride
        self.pastePerformer = pastePerformer
        self.pasteConsumptionConfirmationOverride = pasteConsumptionConfirmationOverride
        self.keepsTranscriptInClipboardHistory = keepsTranscriptInClipboardHistory
    }

    /// Suppresses real delivery during trial speaking (called by RuntimeActivationGate on lazy activation / wrap-up).
    public func setDeliverySuppressed(_ suppressed: Bool) {
        capture.withLock { $0.deliverySuppressed = suppressed }
    }

    public func isDeliverySuppressed() -> Bool {
        capture.withLock { $0.deliverySuppressed }
    }

    public func captureCurrentTarget() async {
        let warmUp = await captureCurrentTarget(preview: isDeliverySuppressed()) { [accessibility] application in
            // Asking for permission can change focus. A grant can only help a
            // later capture. Never replace a missing key-down identity.
            let trusted = AccessibilityPermissionManager.isTrusted()
            if !trusted { _ = AccessibilityPermissionManager.requestTrustForTextDelivery() }
            guard let application else { return nil }
            let pid = application.processIdentifier
            let identity = AppIdentity(bundleId: application.bundleIdentifier ?? "", displayName: application.localizedName)
            let target: CapturedFocusTarget?
            if trusted, let focus = FocusIdentity.read(processIdentifier: pid) {
                target = await accessibility.resolve(focus)
            } else {
                target = nil
            }
            return CapturedSourceApplication(processIdentifier: pid, identity: identity, target: target)
        }
        if let warmUp { AccessibilityPermissionManager.requestEnhancedUserInterface(processIdentifier: warmUp) }
    }

    /// Returns a PID only when the accepted capture needs Electron AX warm-up.
    @discardableResult
    func captureCurrentTarget(
        preview: Bool,
        read: @Sendable (NSRunningApplication?) async -> CapturedSourceApplication?
    ) async -> pid_t? {
        let generation = capture.withLock { state in
            Task.isCancelled ? nil : state.reset(preview: preview)
        }
        guard let generation, !preview else { return nil }

        // Capture the application and AX references before any main-actor hop.
        // A busy UI may process the foreground switch to another app much later.
        guard let source = await read(applicationTracker.dictationApplication()), !Task.isCancelled else { return nil }
        let warmUp = source.focus == nil && AccessibilityPermissionManager.isTrusted()
        return capture.withLock { state -> pid_t? in
            guard !Task.isCancelled, state.generation == generation else { return nil }
            state.source = source
            guard warmUp, state.axActivationRequestedPids.insert(source.processIdentifier).inserted else { return nil }
            return source.processIdentifier
        }
    }

    public func clearCapturedTarget() async {
        _ = capture.withLock { $0.reset(preview: false) }
    }

    public func publish(_ text: String) async -> TranscriptDeliveryOutcome {
        guard !Task.isCancelled else { return .clipboardWriteFailed }
        // A reset must never separate choosing the destination from reserving
        // its only write. Duplicate callers join without owning cancellation.
        let reservation = capture.withLock { state -> (task: Task<TranscriptDeliveryOutcome, Never>, owner: Bool)? in
            guard let destination = state.destination else { return nil }
            if let task = state.publication { return (task, false) }
            let task = Task { await deliver(text, to: destination) }
            state.publication = task
            return (task, true)
        }
        guard let (task, owner) = reservation else { return .pasted }
        guard owner else { return await task.value }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @concurrent
    private func deliver(_ text: String, to destination: Destination) async -> TranscriptDeliveryOutcome {
        guard stillOwns(destination) else { return .clipboardWriteFailed }
        if let externalDelivery { return await externalDelivery(text) }
        let transient = !keepsTranscriptInClipboardHistory()
        guard let write = await PasteTransaction(
            owner: self, text: text, destination: destination, transient: transient
        ) else { return .clipboardWriteFailed }
        guard write.trusted, !Task.isCancelled else { return .copiedToClipboard }

        let probe: PasteConsumptionProbe?
        if let pastePerformer {
            guard await pastePerformer(text, destination.target?.processIdentifier) else { return .copiedToClipboard }
            probe = nil
        } else if let target = destination.target {
            guard await activateIfNeeded(write) else {
                debugLog("paste skipped: original focus unavailable or delivery revoked")
                return .copiedToClipboard
            }
            if write.hasRestore, target.element != nil {
                probe = await accessibility.probe(target, transcript: text)
            } else {
                probe = nil
            }
            guard await paste(write) else { return .copiedToClipboard }
        } else {
            debugLog("paste skipped: no original window")
            return .copiedToClipboard
        }

        if pastePerformer == nil { try? await Task.sleep(for: Self.pasteConsumptionDelay) }
        if write.hasRestore, await write.isCurrent, await waitForPasteConsumption(probe: probe) {
            await write.restoreClipboardIfCurrent()
        }
        return .pasted
    }

    private func stillOwns(_ destination: Destination) -> Bool {
        !Task.isCancelled && capture.withLock { $0.destination == destination }
    }

    private func activateIfNeeded(_ write: PasteTransaction) async -> Bool {
        switch await write.activate() {
        case .unavailable: return false
        case .ready: return true
        case .requested(let pid):
            for _ in 0..<10 {
                guard !Task.isCancelled else { return false }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
            do { try await Task.sleep(for: Self.activationSettlingDelay) } catch { return false }
            guard await write.restoreFocus() else { return false }
            do { try await Task.sleep(for: Self.restoredFocusSettlingDelay) } catch { return false }
            return await write.canPaste
        }
    }

    private func paste(_ write: PasteTransaction) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !Task.isCancelled {
            switch await write.postPasteShortcut() {
            case .posted: return true
            case .unavailable: return false
            case .modifiersHeld:
                guard ContinuousClock.now < deadline else {
                    debugLog("modifier keys still active when paste timeout elapsed")
                    return false
                }
                await Self.waitForModifierRelease(until: deadline) {
                    CGEventSource.flagsState(.combinedSessionState)
                }
            }
        }
        return false
    }

    /// Only synchronous platform transactions hold the pasteboard and the saved
    /// contents. No activation, focus or clipboard authority survives an await.
    @MainActor
    private final class PasteTransaction {
        enum Activation: Sendable { case ready, requested(pid_t), unavailable }
        enum Post: Sendable { case posted, modifiersHeld, unavailable }

        private let owner: FocusedTextTranscriptPublisher
        private let destination: Destination
        private let board: NSPasteboard
        private let change: Int
        private let savedItems: [(type: NSPasteboard.PasteboardType, data: Data)]?
        nonisolated let trusted: Bool
        nonisolated var hasRestore: Bool { savedItems != nil }

        init?(owner: FocusedTextTranscriptPublisher, text: String, destination: Destination, transient: Bool) {
            guard owner.stillOwns(destination) else { return nil }
            self.owner = owner
            self.destination = destination
            if owner.accessibilityTrustOverride == nil {
                _ = AccessibilityPermissionManager.requestTrustForTextDelivery()
            }
            let trusted = owner.accessibilityTrustOverride ?? AccessibilityPermissionManager.isTrusted()
            self.trusted = trusted
            let board = owner.pasteboard()
            self.board = board
            if trusted && transient {
                // An empty snapshot restores an empty board. Nil means keep the transcript.
                savedItems = (board.types ?? []).compactMap { type in
                    board.data(forType: type).map { (type, $0) }
                }
            } else {
                savedItems = nil
            }
            guard owner.stillOwns(destination) else { return nil }
            if let clipboardWriter = owner.clipboardWriter {
                guard clipboardWriter(text) else { return nil }
            } else {
                // History samples each change. Mark the write before inserting the text, without yielding.
                board.clearContents()
                if transient { board.setData(Data(), forType: FocusedTextTranscriptPublisher.transientPasteboardType) }
                guard board.setString(text, forType: .string) else { return nil }
            }
            change = board.changeCount
        }

        var isCurrent: Bool {
            owner.stillOwns(destination) && board.changeCount == change
        }

        func restoreClipboardIfCurrent() {
            guard let savedItems, isCurrent else { return }
            board.clearContents()
            guard !savedItems.isEmpty else { return }
            // Mark the restore before any content becomes visible to clipboard history.
            board.setData(Data(), forType: FocusedTextTranscriptPublisher.transientPasteboardType)
            for item in savedItems { board.setData(item.data, forType: item.type) }
        }

        func activate() -> Activation {
            guard let target = destination.target, isCurrent, AccessibilityPermissionManager.isTrusted() else {
                return .unavailable
            }
            let pid = target.processIdentifier
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return .ready }
            return owner.applicationTracker.activate(processIdentifier: pid) ? .requested(pid) : .unavailable
        }

        var canPaste: Bool {
            guard let target = destination.target else { return false }
            return isCurrent && AccessibilityPermissionManager.isTrusted()
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
        }

        func restoreFocus() -> Bool {
            // Never raise another window after a timeout, a new copy, or a change
            // of foreground application. Electron can lose focus if the field is pressed.
            guard let target = destination.target, canPaste else { return false }
            _ = owner.applicationTracker.activate(processIdentifier: target.processIdentifier)
            guard canPaste,
                  AXUIElementSetAttributeValue(target.applicationElement, kAXFrontmostAttribute as CFString,
                                               kCFBooleanTrue) != .cannotComplete,
                  canPaste,
                  AXUIElementPerformAction(target.windowElement, kAXRaiseAction as CFString) != .cannotComplete,
                  canPaste else { return false }
            return AXUIElementSetAttributeValue(target.windowElement, kAXMainAttribute as CFString,
                                                kCFBooleanTrue) != .cannotComplete
        }

        func postPasteShortcut() -> Post {
            guard let target = destination.target, canPaste else { return .unavailable }
            if FocusedTextTranscriptPublisher.blocksPaste(CGEventSource.flagsState(.combinedSessionState)) {
                return .modifiersHeld
            }
            // Final identity and HID post belong to one turn. Recheck after the
            // bounded AX read in case a key went down or another app took focus.
            guard let source = CGEventSource(stateID: .combinedSessionState) ?? CGEventSource(stateID: .hidSystemState),
                  let current = FocusIdentity.read(processIdentifier: target.processIdentifier, needsField: target.element != nil),
                  FocusedTextTranscriptPublisher.matchesFocus(
                      window: target.windowElement, field: target.element,
                      currentWindow: current.window, currentField: current.field
                  ), canPaste else {
                debugLog("paste skipped: focus, session or clipboard changed")
                return .unavailable
            }
            if FocusedTextTranscriptPublisher.blocksPaste(CGEventSource.flagsState(.combinedSessionState)) {
                return .modifiersHeld
            }
            guard let events = CGEventInputAdapter.shortcutEvents(
                keyCode: FocusedTextTranscriptPublisher.pasteKeyCode,
                flags: .maskCommand,
                source: source
            ) else {
                return .unavailable
            }
            events.forEach { $0.post(tap: .cghidEventTap) }
            return .posted
        }
    }

    // Missing and unsupported attributes are valid on terminals. Transport
    // failures must never turn an unreadable field into a window-only target.
    static func isAbsentAttribute(_ value: AnyObject) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var error = AXError.failure
        guard AXValueGetValue(value as! AXValue, .axError, &error) else { return false }
        return error == .noValue || error == .attributeUnsupported
    }

    /// An unavailable field is safe only when there was no field identity to lose.
    static func matchesFocus(
        window: AXUIElement?, field: AXUIElement?,
        currentWindow: AXUIElement?, currentField: @autoclosure () -> AXUIElement?
    ) -> Bool {
        guard let window, let currentWindow, CFEqual(window, currentWindow) else { return false }
        guard let field else { return true }
        guard let current = currentField() else { return false }
        return CFEqual(field, current)
    }

    /// Paste landing confirmation: for the confirmation conditions see `isPasteConsumed(before:current:transcript:)`.
    /// Both no probe and still unconfirmed at the limit return false; the caller must keep the transcription and must not guess completion of consumption with a fixed delay.
    private func waitForPasteConsumption(probe: PasteConsumptionProbe?) async -> Bool {
        if let pasteConsumptionConfirmationOverride {
            return pasteConsumptionConfirmationOverride
        }
        guard let probe else {
            debugLog("paste consumption unconfirmed: AX probe unavailable")
            return false
        }
        let deadline = ContinuousClock.now + Self.pasteConsumptionConfirmationWindow
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if await accessibility.consumed(probe), !Task.isCancelled, ContinuousClock.now < deadline {
                debugLog("paste consumption confirmed via AX value change containing transcript")
                return true
            }
            try? await Task.sleep(for: Self.pasteConsumptionPollInterval)
        }
        debugLog("paste consumption unconfirmed within grace window")
        return false
    }

    /// Paste consumption judgment: confirmed only when "baseline and new value are both read successfully + value changed + new value contains the full transcription".
    /// Any read failure (nil) counts as unconfirmed: a transient AX failure on a busy target (such as Electron) must not be
    /// treated as a value change, otherwise the old content would be restored before the target reads the clipboard, pasting the old text.
    /// A change whose new value does not contain the transcription (dashboard streaming refresh, React re-render swapping nodes and other unrelated changes) likewise does not count as consumption;
    /// when the target rewrites the pasted text (smart quote normalization, etc.) and the containment check fails, it is treated as unconfirmed, which only means no restore,
    /// and delivery is unaffected.
    static func isPasteConsumed(before: String?, current: String?, transcript: String) -> Bool {
        guard let before, let current, current != before else { return false }
        return current.contains(transcript)
    }

    private static func blocksPaste(_ flags: CGEventFlags) -> Bool {
        !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
    }

    @concurrent
    static func waitForModifierRelease(
        until deadline: ContinuousClock.Instant, flags: @Sendable () -> CGEventFlags
    ) async {
        while !Task.isCancelled, ContinuousClock.now < deadline, blocksPaste(flags()) {
            let next = ContinuousClock.now.advanced(by: .milliseconds(40))
            do { try await Task.sleep(until: min(next, deadline), clock: .continuous) }
            catch { return }
        }
    }
}

extension FocusedTextTranscriptPublisher: TranscriptTargetCapturePort, CapturedFocusedElementSource {
    public func capturedSourceApplication() -> CapturedSourceApplication? {
        capture.withLock { $0.source }
    }
}

/// Read both identities in one bounded call. Recording samples them before
/// joining any UI queue. The main actor checks them immediately before posting.
struct FocusIdentity: @unchecked Sendable {
    // The immutable references are handed to TranscriptAccessibility for
    // classification before publication. No AX reference is retargeted.
    let processIdentifier: pid_t
    let application: AXUIElement
    let window: AXUIElement
    let field: AXUIElement?

    static func read(processIdentifier: pid_t, needsField: Bool = true) -> Self? {
        let app = AXUIElementCreateApplication(processIdentifier)
        guard AXUIElementSetMessagingTimeout(app, 0.1) == .success else {
            debugLog("focus unavailable: cannot limit AX response time pid=\(processIdentifier)")
            return nil
        }
        var names = [kAXFocusedWindowAttribute as String]
        if needsField { names.append(kAXFocusedUIElementAttribute as String) }
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(app, names as CFArray, [], &result)
        guard status == .success, let values = result as? [AnyObject], values.count == names.count,
              CFGetTypeID(values[0]) == AXUIElementGetTypeID() else {
            debugLog("focus unavailable: window pid=\(processIdentifier) status=\(status.rawValue)")
            return nil
        }
        let window = values[0] as! AXUIElement
        let field: AXUIElement?
        if needsField, CFGetTypeID(values[1]) == AXUIElementGetTypeID() {
            field = (values[1] as! AXUIElement)
        } else {
            guard !needsField || FocusedTextTranscriptPublisher.isAbsentAttribute(values[1]) else {
                debugLog("focus unavailable: cannot establish input identity pid=\(processIdentifier)")
                return nil
            }
            field = nil
        }
        return Self(processIdentifier: processIdentifier, application: app, window: window, field: field)
    }
}

/// The capture executor finishes reading the immutable AX identities before
/// publishing them. Subsequent paste probes use their own element reference.
final class CapturedFocusTarget: Sendable {
    private let focus: FocusIdentity
    private let editable: Bool
    let windowBinding: FocusedWindowBinder?
    var processIdentifier: pid_t { focus.processIdentifier }
    var applicationElement: AXUIElement { focus.application }
    var windowElement: AXUIElement { focus.window }
    var rawFocusedElement: AXUIElement? { focus.field }
    var element: AXUIElement? { editable ? focus.field : nil }

    init(focus: FocusIdentity, editable: Bool, windowBinding: FocusedWindowBinder?) {
        self.focus = focus
        self.editable = editable
        self.windowBinding = windowBinding
    }
}

private actor TranscriptAccessibility {
    func resolve(_ focus: FocusIdentity) -> CapturedFocusTarget? {
        guard !Task.isCancelled, AccessibilityPermissionManager.isTrusted() else { return nil }
        let editable: Bool
        if let field = focus.field {
            guard let result = isEditableInput(field) else {
                debugLog("focus unavailable: AX input classification failed pid=\(focus.processIdentifier)")
                return nil
            }
            editable = result
        } else {
            editable = false
        }
        guard !Task.isCancelled else { return nil }
        guard AXUIElementSetMessagingTimeout(focus.window, 0.1) == .success else {
            debugLog("focus unavailable: cannot limit AX window response time pid=\(focus.processIdentifier)")
            return nil
        }
        let binder = FocusedWindowBinder(windowElement: focus.window, processIdentifier: focus.processIdentifier)
        return CapturedFocusTarget(focus: focus, editable: editable, windowBinding: binder)
    }

    private func isEditableInput(_ field: AXUIElement) -> Bool? {
        let names = [kAXEnabledAttribute as String, kAXRoleAttribute as String, kAXSubroleAttribute as String, "AXEditable"]
        var result: CFArray?
        guard AXUIElementSetMessagingTimeout(field, 0.25) == .success,
              AXUIElementCopyMultipleAttributeValues(field, names as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == names.count else { return nil }
        if values[0] as? Bool == false { return false }
        if values[3] as? Bool == true { return true }
        let role = values[1] as? String
        let subrole = values[2] as? String
        if let role, [kAXTextFieldRole, kAXTextAreaRole, "AXSearchField", kAXComboBoxRole].contains(role) {
            return true
        }
        if role == kAXGroupRole, subrole?.lowercased().contains("text") == true { return true }
        guard values.allSatisfy({ CFGetTypeID($0) != AXValueGetTypeID() || FocusedTextTranscriptPublisher.isAbsentAttribute($0) }) else {
            return nil
        }
        return false
    }

    func probe(_ target: CapturedFocusTarget, transcript: String) -> PasteConsumptionProbe? {
        guard !Task.isCancelled, AccessibilityPermissionManager.isTrusted(), let original = target.element,
              let focus = FocusIdentity.read(processIdentifier: target.processIdentifier),
              CFEqual(focus.window, target.windowElement), let field = focus.field, CFEqual(original, field),
              AXUIElementSetMessagingTimeout(field, 0.25) == .success,
              let baseline = stringValue(for: field) else { return nil }
        return PasteConsumptionProbe(element: field, valueBeforePaste: baseline, transcript: transcript)
    }

    func consumed(_ probe: PasteConsumptionProbe) -> Bool {
        guard !Task.isCancelled, AccessibilityPermissionManager.isTrusted() else { return false }
        return FocusedTextTranscriptPublisher.isPasteConsumed(
            before: probe.valueBeforePaste, current: stringValue(for: probe.element), transcript: probe.transcript
        )
    }

    private func stringValue(for element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

/// Paste landing probe: target input field + AX value snapshot before the paste + transcription text.
/// Only TranscriptAccessibility reads the AX reference. The caller holds this immutable handle between polls.
private struct PasteConsumptionProbe: @unchecked Sendable {
    let element: AXUIElement
    let valueBeforePaste: String
    let transcript: String
}
