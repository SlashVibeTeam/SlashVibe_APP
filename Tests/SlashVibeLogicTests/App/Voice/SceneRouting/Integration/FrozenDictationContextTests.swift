import ApplicationServices
import Foundation
import SlashVibeDomain
@testable import SlashVibeApplication
import Testing
@testable import SlashVibeInfrastructure

@Suite
@MainActor
struct FrozenDictationContextTests {
    @Test(.bug(id: "voice-frozen-context-ui-stall", "Reading an already captured destination could hold up recognition behind the UI"))
    func recognitionCanReadTheOriginalAppAndWindowWhileTheUIIsBusy() async {
        let publisher = FocusedTextTranscriptPublisher(applicationTracker: FrontmostApplicationTracker())
        let adapter = SceneEnvironmentCaptureAdapter(
            rulesProvider: FixedSceneRulesProvider(), focusedElementProvider: publisher
        )
        let original = Self.source(pid: 101)
        await publisher.captureCurrentTarget(preview: false) { _ in original }

        let finished = DispatchSemaphore(value: 0)
        let reading = Task.detached {
            defer { finished.signal() }
            let app = await adapter.captureAppIdentity(includeBrowserURL: false)
            return (app, await publisher.capturedSourceApplication()?.windowBinding?.bind())
        }
        #expect(finishedBeforeResuming(finished))
        let result = await reading.value
        #expect(result.0 == original.identity)
        #expect(result.1?.windowID == 101)
    }

    @Test(.bug(id: "voice-lazy-window-hit", "An ambiguous visual window made recognition wait for AppKit"))
    func delayedHitCannotBlockReadingTheDestinationOrOutliveItsRecording() async throws {
        let publisher = FocusedTextTranscriptPublisher(applicationTracker: FrontmostApplicationTracker())
        let original = Self.source(pid: 101, overlapping: true)
        let adapter = SceneEnvironmentCaptureAdapter(
            rulesProvider: FixedSceneRulesProvider(), focusedElementProvider: publisher
        )
        let entered = DispatchSemaphore(value: 0)
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        await publisher.captureCurrentTarget(preview: false) { _ in original }
        let binding = try #require(original.windowBinding)
        let hit = Task.detached {
            await binding.bind { _ in
                entered.signal()
                for await _ in resume.stream { break }
                return 101
            }
        }
        try #require(finishedBeforeResuming(entered))
        let identity = await adapter.captureAppIdentity(includeBrowserURL: false)
        #expect(identity == original.identity)
        let next = Self.source(pid: 201)
        await publisher.captureCurrentTarget(preview: false) { _ in next }
        #expect(!publisher.isCurrent(original))
        hit.cancel()
        resume.continuation.finish()
        #expect(await hit.value == nil)
        #expect(publisher.isCurrent(next))
    }

    @Test(arguments: [false, true])
    func recognitionStartsWithoutWaitingForOptionalHitTesting(_ enabled: Bool) async throws {
        let source = Self.source(pid: 101, overlapping: true)
        let binding = try #require(source.windowBinding)
        let lines = SuspendedWindowHit(binding: binding)
        defer { lines.resume.continuation.finish() }
        let starter = MockSpeechSessionStarter()
        let runner = await makeTestVoiceRunner(
            starter: starter,
            settings: VoiceInputSettings(polishEnabled: true, language: nil, sampleRate: 16_000,
                                         useScreenOCRContext: enabled),
            screenLineCapturer: lines
        )
        await runner.handleKeyDown(source: .onScreenButton)
        try #require(await eventuallyHolds { await runner.session?.state == .recording })
        if enabled {
            try #require(finishedBeforeResuming(lines.entered))
        } else {
            #expect(!lines.didEnter)
        }
        await runner.cancel()
        lines.resume.continuation.finish()
    }

    @Test
    func aHitCanOnlyChooseAnOriginalMatchingWindow() async throws {
        let frame = CGRect(x: 10, y: 20, width: 400, height: 300)
        let time = Date()
        let binder = try #require(FocusedWindowBinder(
            frame: frame, processIdentifier: 101, frozenAt: time,
            windows: [(11, frame, nil), (12, frame, nil), (13, frame.offsetBy(dx: 30, dy: 0), nil)]
        ))
        let selected = await binder.bind { _ in 12 }
        #expect(selected?.windowID == 12)
        #expect(selected?.frozenAt == time)
        let moved = await binder.bind { _ in 13 }
        let new = await binder.bind { _ in 14 }
        #expect(moved == nil)
        #expect(new == nil)
    }

    @Test
    func cancelledReadersCannotPickUpTheNextRecordingWhileTheUIIsBusy() async {
        let publisher = FocusedTextTranscriptPublisher(applicationTracker: FrontmostApplicationTracker())
        let adapter = SceneEnvironmentCaptureAdapter(
            rulesProvider: FixedSceneRulesProvider(), focusedElementProvider: publisher
        )
        let ocr = VisionHostScreenLineCaptureAdapter(windowProvider: publisher)
        let next = Self.source(pid: 201)
        await publisher.captureCurrentTarget(preview: false) { _ in next }
        let finished = DispatchSemaphore(value: 0)
        let delayed = Task.detached {
            defer { finished.signal() }
            withUnsafeCurrentTask { $0?.cancel() }
            let identity = await adapter.captureAppIdentity(includeBrowserURL: false)
            let lines = await ocr.captureLines(in: HostScreenRect(x: 0, y: 0, width: 40, height: 40))
            return (identity, lines)
        }
        #expect(finishedBeforeResuming(finished))
        let result = await delayed.value
        #expect(result.0 == AppIdentity(bundleId: ""))
        #expect(result.1 == .unavailable(.deadlineExceeded))
    }

    @Test
    func aLateCaptureCannotReplaceTheNextRecordingsAppWindowOrFocus() async throws {
        let publisher = FocusedTextTranscriptPublisher(applicationTracker: FrontmostApplicationTracker())
        let adapter = SceneEnvironmentCaptureAdapter(
            rulesProvider: FixedSceneRulesProvider(), focusedElementProvider: publisher
        )
        let first = Self.source(pid: 101)
        let next = Self.source(pid: 201)
        await publisher.captureCurrentTarget(preview: false) { _ in
            await publisher.captureCurrentTarget(preview: false) { _ in next }
            return first
        }
        let current = try #require(publisher.capturedSourceApplication())
        #expect(await adapter.captureAppIdentity(includeBrowserURL: false) == next.identity)
        let frozen = await current.windowBinding?.bind()
        #expect(frozen?.windowID == 201)
        let window = try #require(current.window)
        let field = try #require(current.focus?.element)
        let nextWindow = try #require(next.window)
        let nextField = try #require(next.focus?.element)
        #expect(CFEqual(window, nextWindow))
        #expect(CFEqual(field, nextField))
        await publisher.clearCapturedTarget()
        #expect(await adapter.captureAppIdentity(includeBrowserURL: false) == AppIdentity(bundleId: ""))
        #expect(publisher.capturedSourceApplication() == nil)
    }

    // Deliberately hold the main actor until the reader finishes. Bound regressions
    // so a reader queued behind the UI cannot hang the rest of the suite.
    private func finishedBeforeResuming(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 2) == .success
    }

    // Distinct AX handles exercise identity comparisons without messaging another process.
    private static func source(pid: pid_t, overlapping: Bool = false) -> CapturedSourceApplication {
        let focus = FocusIdentity(
            processIdentifier: pid, application: AXUIElementCreateApplication(pid),
            window: AXUIElementCreateApplication(pid + 1), field: AXUIElementCreateApplication(pid + 2)
        )
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        var windows: [(CGWindowID, CGRect, String?)] = [(CGWindowID(pid), frame, nil)]
        if overlapping { windows.append((CGWindowID(pid + 1), frame, nil)) }
        let window = FocusedWindowBinder(frame: frame, processIdentifier: pid, frozenAt: Date(), windows: windows)
        return CapturedSourceApplication(
            processIdentifier: pid, identity: AppIdentity(bundleId: "example.\(pid)"),
            target: CapturedFocusTarget(focus: focus, editable: true, windowBinding: window)
        )
    }
}

private final class SuspendedWindowHit: HostScreenLineSource, Sendable {
    let binding: FocusedWindowBinder
    let entered = DispatchSemaphore(value: 0)
    let resume = AsyncStream<Void>.makeStream()
    var didEnter: Bool { entered.wait(timeout: .now()) == .success }

    init(binding: FocusedWindowBinder) { self.binding = binding }

    func captureLines() async -> HostScreenLinesCaptureResult {
        _ = await binding.bind { [self] _ in
            entered.signal()
            for await _ in resume.stream { break }
            return 101
        }
        return .unavailable(.deadlineExceeded)
    }
}
