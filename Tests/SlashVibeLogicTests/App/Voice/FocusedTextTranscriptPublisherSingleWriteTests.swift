import AppKit
import ApplicationServices
import os
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

@MainActor
private func deliveryTestBoard() -> NSPasteboard {
    NSPasteboard(name: .init("SlashVibe.Tests.Delivery.\(ProcessInfo.processInfo.processIdentifier)"))
}

@Suite(.serialized)
struct FocusedTextTranscriptPublisherSingleWriteTests {
    @Test @MainActor
    func pasteWaitsForCommandControlAndOptionWithoutPollingTheUI() async {
        let keys = OSAllocatedUnfairLock<[CGEventFlags]>(
            initialState: [.maskCommand, .maskControl, .maskAlternate, .maskShift])
        await FocusedTextTranscriptPublisher.waitForModifierRelease(until: .now.advanced(by: .seconds(2))) {
            #expect(!Thread.isMainThread)
            return keys.withLock { flags in
                guard !flags.isEmpty else {
                    Issue.record("Shift alone must not delay paste")
                    return []
                }
                return flags.removeFirst()
            }
        }
        #expect(keys.withLock { $0.isEmpty })
    }

    @Test
    func expiredOrCancelledDeliveryDoesNotPollHeldKeys() async {
        await FocusedTextTranscriptPublisher.waitForModifierRelease(until: .now) {
            Issue.record("expired wait read a key")
            return []
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await FocusedTextTranscriptPublisher.waitForModifierRelease(until: .now.advanced(by: .seconds(2))) {
                Issue.record("cancelled wait read a key")
                return []
            }
        }
        await cancelled.value
    }

    @Test(.bug(id: "voice-focus-after-ui-stall", "A queued focus lookup could select a later window"))
    @MainActor
    func dictationSamplesFocusBeforeTheUIResumes() async {
        let publisher = FocusedTextTranscriptPublisher(applicationTracker: FrontmostApplicationTracker())
        let sampled = DispatchSemaphore(value: 0)
        let capture = Task.detached {
            await publisher.captureCurrentTarget(preview: false) { _ in
                sampled.signal()
                return nil
            }
        }
        // Deliberately keep the main actor busy until the AX request starts.
        func sampledBeforeResuming() -> Bool { sampled.wait(timeout: .now() + 2) == .success }
        #expect(sampledBeforeResuming())
        _ = await capture.value
    }

    @Test @MainActor
    func anOutstandingFocusReadCannotRestoreTheClearedSourceOrReplacePractice() async {
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            externalDelivery: { _ in Issue.record("external preview delivery"); return .pasted }
        )
        let original = CapturedSourceApplication(
            processIdentifier: 101, identity: AppIdentity(bundleId: "example.App"), target: nil
        )
        await publisher.captureCurrentTarget(preview: false) { _ in
            await publisher.clearCapturedTarget()
            return original
        }
        #expect(publisher.capturedSourceApplication() == nil)
        await publisher.captureCurrentTarget(preview: false) { _ in
            publisher.setDeliverySuppressed(true)
            await publisher.captureCurrentTarget()
            publisher.setDeliverySuppressed(false)
            return original
        }
        #expect(publisher.capturedSourceApplication() == nil)
        #expect(await publisher.publish("preview") == .pasted)
    }

    @Test
    func aTimedOutFocusQueryCannotAuthorizeWindowOnlyPaste() throws {
        func allowsMissingInput(_ status: AXError) throws -> Bool {
            var value = status
            let attribute = AXValueCreate(.axError, &value)
            return FocusedTextTranscriptPublisher.isAbsentAttribute(try #require(attribute))
        }
        #expect(try allowsMissingInput(.noValue))
        #expect(try allowsMissingInput(.attributeUnsupported))
        #expect(try !allowsMissingInput(.cannotComplete))
        #expect(try !allowsMissingInput(.invalidUIElement))
    }

    @Test
    func pasteRequiresTheOriginalWindowAndAnyFieldThatWasReadableAtStart() {
        // Identity comparisons need no Accessibility permission or interaction with another process.
        let window = AXUIElementCreateApplication(101)
        let field = AXUIElementCreateApplication(102)
        let other = AXUIElementCreateApplication(103)
        func allows(_ original: AXUIElement?, _ visible: AXUIElement?, _ focused: AXUIElement?) -> Bool {
            FocusedTextTranscriptPublisher.matchesFocus(
                window: window, field: original, currentWindow: visible, currentField: focused
            )
        }
        #expect(allows(field, window, field))
        #expect(allows(nil, window, nil))
        #expect(allows(nil, window, field))
        #expect(!allows(nil, nil, nil))
        #expect(!allows(nil, other, nil))
        #expect(!allows(field, nil, field))
        #expect(!allows(field, other, field))
        #expect(!allows(field, window, nil))
        #expect(!allows(field, window, other))
    }

    @Test @MainActor
    func leavingPracticeBeforeTheFinalResultCannotEnableDelivery() async {
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            externalDelivery: { _ in Issue.record("external preview delivery"); return .pasted }
        )
        publisher.setDeliverySuppressed(true)
        await publisher.captureCurrentTarget()
        publisher.setDeliverySuppressed(false)
        #expect(await publisher.publish("preview") == .pasted)
    }

    @Test @MainActor
    func anAppIdentityWithoutTheOriginalWindowLeavesTheTextForManualPaste() async {
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pasteboard: deliveryTestBoard
        )
        await publisher.captureCurrentTarget(preview: false) { _ in
            CapturedSourceApplication(
                processIdentifier: 101, identity: AppIdentity(bundleId: "example.App"), target: nil
            )
        }
        #expect(await publisher.publish("manual") == .copiedToClipboard)
        #expect(deliveryTestBoard().string(forType: .string) == "manual")
    }

    @Test(.bug(id: "voice-repeated-dictation-missing", "A second recording of the same words reported a paste without delivering them"),
          arguments: [false, true])
    @MainActor
    func identicalWordsInTwoRecordingsReachEachDestination(changedWindow: Bool) async {
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: paste.handler, pasteboard: deliveryTestBoard
        )
        await publisher.captureCurrentTarget(preview: false) { _ in Self.input(window: 102) }
        #expect(await publisher.publish("yes") == .pasted)
        await publisher.clearCapturedTarget()
        await publisher.captureCurrentTarget(preview: false) { _ in Self.input(window: changedWindow ? 103 : 102) }
        #expect(await publisher.publish("yes") == .pasted)
        #expect(paste.received == ["yes", "yes"])
    }

    @Test(.bug(id: "voice-repeated-dictation-copy", "A previous paste could hide a focus change and skip the next clipboard write"))
    @MainActor
    func losingFocusDuringTheSecondRecordingLeavesRepeatedWordsForManualPaste() async {
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: { text, pid in
                _ = await paste.handler(text, pid)
                return await paste.callCount == 1
            }, pasteboard: deliveryTestBoard
        )
        await publisher.captureCurrentTarget(preview: false) { _ in Self.input(window: 102) }
        #expect(await publisher.publish("yes") == .pasted)
        await publisher.clearCapturedTarget()
        let board = deliveryTestBoard()
        board.clearContents()
        board.setString("other copy", forType: .string)
        await publisher.captureCurrentTarget(preview: false) { _ in Self.input(window: 102) }
        #expect(await publisher.publish("yes") == .copiedToClipboard)
        #expect(board.string(forType: .string) == "yes")
    }

    @Test @MainActor
    func duplicateResultsShareOneDeliveryWhilePresentationIsBusy() async {
        let writes = OSAllocatedUnfairLock(initialState: [String]())
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            externalDelivery: { text in
                writes.withLock { $0.append(text) }
                return .copiedToClipboard
            }
        )
        let done = DispatchSemaphore(value: 0)
        let deliveries = Task.detached {
            defer { done.signal() }
            return await withTaskGroup(of: TranscriptDeliveryOutcome.self) { group in
                for _ in 0..<16 { group.addTask { await publisher.publish("first") } }
                var results: [TranscriptDeliveryOutcome] = []
                for await result in group { results.append(result) }
                return results
            }
        }
        func finishedBeforeRedraw() -> Bool { done.wait(timeout: .now() + 2) == .success }
        #expect(finishedBeforeRedraw())
        #expect(await deliveries.value == Array(repeating: .copiedToClipboard, count: 16))
        await publisher.clearCapturedTarget()
        #expect(await publisher.publish("second") == .copiedToClipboard)
        #expect(writes.withLock { $0 } == ["first", "second"])
    }

    @Test(arguments: [false, true])
    @MainActor
    func duplicateResultsForOneRecordingShareOnePasteOrCopy(pasted: Bool) async {
        let paste = RecordingPastePerformer(result: pasted)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: paste.handler, pasteboard: deliveryTestBoard
        )
        await publisher.captureCurrentTarget(preview: false) { _ in Self.input(window: 102) }
        let expected: TranscriptDeliveryOutcome = pasted ? .pasted : .copiedToClipboard
        async let first = publisher.publish("once")
        async let repeated = publisher.publish("once")
        let results = await [first, repeated]
        #expect(results == [expected, expected])
        let board = deliveryTestBoard()
        board.clearContents()
        board.setString("new copy", forType: .string)
        #expect(await publisher.publish("late revision") == expected)
        #expect(board.string(forType: .string) == "new copy")
        #expect(paste.received == ["once"])
    }

    private static func input(window: pid_t) -> CapturedSourceApplication {
        let focus = FocusIdentity(
            processIdentifier: 101, application: AXUIElementCreateApplication(101),
            window: AXUIElementCreateApplication(window), field: AXUIElementCreateApplication(window + 10)
        )
        return CapturedSourceApplication(
            processIdentifier: 101, identity: AppIdentity(bundleId: "example.App"),
            target: CapturedFocusTarget(focus: focus, editable: true, windowBinding: nil)
        )
    }

    enum Revocation: CaseIterable, Sendable { case clear, suppress, cancel }

    @Test(arguments: Revocation.allCases)
    @MainActor
    func aRevokedRecordingCannotRestoreTheClipboardEvenWithUnknownFocus(_ reason: Revocation) async throws {
        let board = deliveryTestBoard()
        board.clearContents()
        board.setString("original", forType: .string)
        let confirmation = AsyncStream<Void>.makeStream()
        let posted = OSAllocatedUnfairLock(initialState: false)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: { _, _ in
                posted.withLock { $0 = true }
                // Cancellation can end the wait, but cannot undo an already posted paste.
                for await _ in confirmation.stream { break }
                return true
            },
            pasteConsumptionConfirmationOverride: true, pasteboard: deliveryTestBoard
        )
        let delivery = Task { await publisher.publish("transcript") }
        defer { confirmation.continuation.finish() }
        try #require(await eventuallyHolds { posted.withLock { $0 } })
        switch reason {
        case .clear: await publisher.clearCapturedTarget()
        case .suppress: publisher.setDeliverySuppressed(true)
        case .cancel: delivery.cancel()
        }
        confirmation.continuation.yield(())
        #expect(await delivery.value == .pasted)
        #expect(board.string(forType: .string) == "transcript")
    }

    @Test(.bug(id: "paste-restore-overwrites-new-copy", "A delayed confirmation could replace a newer clipboard item"))
    @MainActor
    func aNewCopyWhileTheTargetReadsThePasteSurvivesConfirmation() async {
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: { _, _ in
                await MainActor.run {
                    let board = deliveryTestBoard()
                    board.clearContents()
                    return board.setString("new copy", forType: .string)
                }
            },
            pasteConsumptionConfirmationOverride: true, pasteboard: deliveryTestBoard
        )
        #expect(await publisher.publish("transcript") == .pasted)
        #expect(deliveryTestBoard().string(forType: .string) == "new copy")
    }

    @Test @MainActor
    func cancellingBeforeDeliveryLeavesTheClipboardAndTargetAlone() async {
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: paste.handler, clipboardWriter: { _ in Issue.record("cancelled copy"); return true }
        )
        let task = Task { await publisher.publish("old session") }
        task.cancel()
        _ = await task.value
        #expect(paste.callCount == 0)
    }

    @Test @MainActor
    func clipboardFailureDoesNotPasteOrReportSuccess() async {
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(), accessibilityTrustOverride: true,
            pastePerformer: paste.handler, clipboardWriter: { _ in false }
        )
        #expect(await publisher.publish("retained transcript") == .clipboardWriteFailed)
        #expect(paste.callCount == 0)
    }

    @Test
    @MainActor
    func pasteFailureReturnsCopiedToClipboardWithoutRetryingInsertion() async throws {
        let pasteboard = deliveryTestBoard()
        pasteboard.clearContents()
        let paste = RecordingPastePerformer(result: false)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            accessibilityTrustOverride: true,
            pastePerformer: paste.handler, pasteboard: deliveryTestBoard
        )

        let outcome = await publisher.publish("once-only")

        #expect(outcome == .copiedToClipboard)
        #expect(paste.callCount == 1)
        #expect(paste.received == ["once-only"])
        // Paste-failure fallback: the transcript stays on the clipboard for manual Cmd+V; under the default policy it carries the transient marker and does not enter history.
        #expect(pasteboard.string(forType: .string) == "once-only")
        #expect(pasteboard.types?.contains(FocusedTextTranscriptPublisher.transientPasteboardType) == true)
        _ = publisher
    }

    /// Trial dictation (onboarding preview) suppression: the paste channel is not called, nominal pasted is returned, the transcript only enters history.
    @Test
    @MainActor
    func deliverySuppressedSkipsPastePathEntirely() async throws {
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            accessibilityTrustOverride: true,
            pastePerformer: paste.handler, pasteboard: deliveryTestBoard
        )
        publisher.setDeliverySuppressed(true)

        let outcome = await publisher.publish("trial-transcript")

        #expect(outcome == .pasted)
        #expect(paste.callCount == 0)
        publisher.setDeliverySuppressed(false)
    }

    /// Default clipboard policy: after confirming the target has consumed it, restore the clipboard content from before the paste;
    /// both the transcript write and the restore write carry the transient marker.
    @Test(arguments: [nil, "original-clipboard"] as [String?])
    @MainActor
    func confirmedPasteRestoresPreviousClipboardByDefault(_ original: String?) async throws {
        let pasteboard = deliveryTestBoard()
        pasteboard.clearContents()
        if let original { pasteboard.setString(original, forType: .string) }
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            accessibilityTrustOverride: true,
            pastePerformer: paste.handler,
            pasteConsumptionConfirmationOverride: true, pasteboard: deliveryTestBoard
        )

        let outcome = await publisher.publish("transcript")

        #expect(outcome == .pasted)
        #expect(paste.callCount == 1)
        // The transcript write carries the transient marker: clipboard history tools do not record the transcript.
        #expect(paste.pasteboardTypesAtCall.first?.contains(FocusedTextTranscriptPublisher.transientPasteboardType.rawValue) == true)
        // After the paste, the original content is restored, and the restore write also carries the transient marker (the old content's timestamp/ordering is not refreshed).
        #expect(pasteboard.string(forType: .string) == original)
        if original == nil {
            #expect(pasteboard.types?.isEmpty != false)
        } else {
            #expect(pasteboard.types?.contains(FocusedTextTranscriptPublisher.transientPasteboardType) == true)
        }
    }

    /// Cmd+V only means the event has been delivered; when it cannot be confirmed that the target consumed it, the old clipboard must not be restored,
    /// otherwise an App that handles the event late would paste the old content. The delivery result is still pasted: targets whose AX value cannot be read
    /// (browser web inputs, Electron, terminals) must not prompt the user to paste manually because of this.
    @Test(arguments: [false, true])
    @MainActor
    func unconfirmedPasteReportsPastedAndLeavesTranscriptOnClipboard(keepsHistory: Bool) async throws {
        let pasteboard = deliveryTestBoard()
        pasteboard.clearContents()
        pasteboard.setString("original-clipboard", forType: .string)
        let paste = RecordingPastePerformer(result: true)
        let publisher = FocusedTextTranscriptPublisher(
            applicationTracker: FrontmostApplicationTracker(),
            accessibilityTrustOverride: true,
            pastePerformer: paste.handler,
            pasteConsumptionConfirmationOverride: false,
            keepsTranscriptInClipboardHistory: { keepsHistory }, pasteboard: deliveryTestBoard
        )

        let outcome = await publisher.publish("transcript")

        #expect(outcome == .pasted)
        #expect(paste.callCount == 1)
        #expect(pasteboard.string(forType: .string) == "transcript")
        #expect((pasteboard.types?.contains(FocusedTextTranscriptPublisher.transientPasteboardType) == true) == !keepsHistory)
    }

    /// Consumption verdict: any single AX read failure (nil) must not be treated as a value change — a transient failure of a busy target,
    /// if counted as consumption, would restore the old content before the target reads the clipboard and paste the old text out.
    @Test
    func pasteConsumptionRequiresSuccessfulReadsOnBothSides() {
        #expect(FocusedTextTranscriptPublisher.isPasteConsumed(before: "", current: nil, transcript: "transcript") == false)
        #expect(FocusedTextTranscriptPublisher.isPasteConsumed(before: nil, current: "transcript", transcript: "transcript") == false)
        #expect(FocusedTextTranscriptPublisher.isPasteConsumed(before: nil, current: nil, transcript: "transcript") == false)
    }

}

@MainActor
private final class RecordingPastePerformer {
    private let box: PastePerformerBox
    let handler: @Sendable (_ text: String, _ processIdentifier: pid_t?) async -> Bool

    var callCount: Int { box.callCount }
    var received: [String] { box.received }
    /// The type on the clipboard (rawValue) at each paste call, used to assert when the transient marker is written.
    var pasteboardTypesAtCall: [[String]] { box.pasteboardTypes }

    init(result: Bool) {
        let box = PastePerformerBox()
        self.box = box
        self.handler = { text, _ in
            let types = await MainActor.run {
                deliveryTestBoard().types?.map(\.rawValue) ?? []
            }
            box.record(text: text, pasteboardTypes: types)
            return result
        }
    }
}

private final class PastePerformerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedReceived: [String] = []
    private var storedCallCount = 0
    private var storedPasteboardTypes: [[String]] = []

    func record(text: String, pasteboardTypes: [String]) {
        lock.lock()
        storedCallCount += 1
        storedReceived.append(text)
        storedPasteboardTypes.append(pasteboardTypes)
        lock.unlock()
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCallCount
    }

    var received: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedReceived
    }

    var pasteboardTypes: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return storedPasteboardTypes
    }
}
