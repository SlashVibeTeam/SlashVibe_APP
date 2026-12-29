import AppKit
import os
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeInfrastructure

@HostConversationActor
@Suite
struct CodexConversationScrollAdapterTests {
    final class Observation: ConversationScrollWindowSubscription {
        var cancelled = false
        func cancel() { cancelled = true }
    }

    @HostConversationActor
    private final class Fixture {
        let node = AXUIElementCreateApplication(99999)
        var resolutions = 0
        var frame = CGRect(x: 100, y: 50, width: 1000, height: 800)
        var offset = CGPoint(x: 600, y: 300)
        var pid: pid_t = 99999
        let trusted = OSAllocatedUnfairLock(initialState: true)
        var sameWindow = true
        var sampledFrame: CGRect? { sameWindow ? frame : nil }
        var focusPause: ScrollProbePause?
        var failResolution = false
        var changes: (@HostConversationActor (ConversationScrollWindowChange) -> Void)?
        var observations: [Observation] = []
        var points: [CGPoint] = []
        lazy var adapter = CodexConversationScrollAdapter(
            window: ConversationScrollWindow(
                foregroundPID: { [unowned self] in pid },
                isForeground: { [unowned self] in pid == $0 },
                send: { [unowned self] _, point in points.append(point) },
                observe: { [unowned self] _, callback in
                    changes = callback
                    let observation = Observation()
                    observations.append(observation)
                    return observation
                }
            ),
            resolveTarget: { [unowned self] pid in
                try await self.resolve(pid: pid)
            },
            focusedFrame: { [unowned self] _ in
                let sampled = await self.sampledFrame
                await self.focusPause?.wait()
                return sampled
            },
            isTrusted: { [trusted] in trusted.withLock { $0 } }
        )

        private func resolve(pid: pid_t) throws -> ConversationScrollTarget {
            resolutions += 1
            if failResolution { throw HostConversationScrollError.targetUnavailable }
            #expect(pid == 99999)
            return ConversationScrollTarget(pid: 99999, window: node, windowFrame: frame, relativePoint: offset)
        }
    }
    private let first = JumpAnchor.application(.codexThread(id: "first"))

    @Test(.bug(id: "scroll-waits-for-presentation", "A busy SlashVibe window stalled host gesture delivery"))
    func aScrollFrameReachesTheHostBeforePresentationResumes() async throws {
        let frame = await MainActor.run {
            let posted = DispatchSemaphore(value: 0)
            let frame = Task { @HostConversationActor in
                let f = Fixture()
                try await f.adapter.prepare(for: .application(.codexThread(id: "first")))
                try await f.adapter.scroll(pixels: 8)
                if f.points.count == 1 { posted.signal() }
            }
            #expect(posted.wait(timeout: .now() + 1) == .success)
            return frame
        }
        try await frame.value
    }

    @Test
    func moveAcrossDisplaysTranslatesRelativePointWithoutResolution() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        let pause = ScrollProbePause()
        f.focusPause = pause
        let frame = Task { try await f.adapter.scroll(pixels: 8) }
        try #require(await eventuallyHolds { await pause.entered })
        f.frame = CGRect(x: -1400, y: -800, width: 1000, height: 800)
        f.changes?(.moved)
        pause.resume()
        try await frame.value
        #expect(f.resolutions == 1)
        #expect(f.points == [CGPoint(x: -800, y: -500)])
    }

    @Test
    func permissionRevokedDuringFocusValidationRejectsAPreviouslyValidFrame() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        let pause = ScrollProbePause()
        f.focusPause = pause
        let frame = Task { try await f.adapter.scroll(pixels: 8) }
        try #require(await eventuallyHolds { await pause.entered })
        f.trusted.withLock { $0 = false }
        pause.resume()
        await #expect(throws: HostConversationScrollError.permissionMissing) { try await frame.value }
        #expect(f.points.isEmpty)
    }

    @Test
    func resizeAutomaticallyRecalibratesBeforeAnotherPixelIsSent() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        f.offset = CGPoint(x: 450, y: 200)
        f.changes?(.resized)
        try await f.adapter.scroll(pixels: 8)
        #expect(f.resolutions == 2 && f.observations[0].cancelled)
        #expect(f.points == [CGPoint(x: 450, y: 200)])
    }

    @Test
    func failedResizeCannotDeliverToOldPoint() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.failResolution = true
        f.changes?(.resized)
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 8) }
        #expect(f.points.isEmpty)
        f.failResolution = false
        try await f.adapter.prepare(for: first)
        try await f.adapter.scroll(pixels: 8)
        #expect(f.resolutions == 3 && f.points.count == 1)
    }

    @Test
    func newSessionAndFocusChangeDiscardOldCalibration() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.adapter.resetTarget()
        #expect(f.observations[0].cancelled)
        try await f.adapter.prepare(for: .application(.codexThread(id: "second")))
        #expect(f.resolutions == 2)
        f.changes?(.focusChanged)
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 8) }
        #expect(f.points.isEmpty)
    }

    @Test
    func foregroundGuardStopsWithoutQueryingOrSending() async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.pid = 123
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 8) }
        #expect(f.resolutions == 1 && f.points.isEmpty)
    }

    @Test(.bug(id: "codex-scroll-after-revocation", "Cached scroll targets outlived Accessibility permission"),
          arguments: [true, false])
    func revocationStopsCurrentAndCachedGestures(reuse: Bool) async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.trusted.withLock { $0 = false }
        if reuse {
            f.adapter.clearTarget()
            await #expect(throws: HostConversationScrollError.permissionMissing) { try await f.adapter.prepare(for: first) }
        } else {
            await #expect(throws: HostConversationScrollError.permissionMissing) { try await f.adapter.scroll(pixels: 8) }
        }
        f.trusted.withLock { $0 = true }
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 8) }
        #expect(f.points.isEmpty)
        try await f.adapter.prepare(for: first)
        try await f.adapter.scroll(pixels: 8)
        #expect(f.points.count == 1 && f.resolutions == 2)
    }

    @Test(.bug(id: "codex-scroll-wrong-window", "A change of focused window can precede its AX notification"),
          arguments: [true, false])
    func anotherWindowOfTheSameProcessNeverReceivesTheGesture(reuse: Bool) async throws {
        let f = Fixture()
        try await f.adapter.prepare(for: first)
        f.sameWindow = false
        if reuse {
            f.adapter.clearTarget()
            await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.prepare(for: first) }
        }
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 8) }
        #expect(f.points.isEmpty)
    }
}
