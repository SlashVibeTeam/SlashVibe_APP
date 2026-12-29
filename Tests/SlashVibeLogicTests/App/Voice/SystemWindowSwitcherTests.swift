import Foundation
import os
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
@MainActor
struct SystemWindowSwitcherTests {
    @Test
    func aBusyInterfaceDoesNotDelayWindowDiscovery() async {
        let desktop = WindowSwitchDesktop()
        let switcher = SystemWindowSwitcher(system: desktop)
        let turn = Task.detached { await switcher.switchWindow(direction: .next) }
        #expect(desktop.discoveredCandidates())
        #expect(desktop.activations.isEmpty)
        #expect(await turn.value == .switchedWindow)
        #expect(desktop.activations == [2])
    }

    @Test
    func overlappingCallLeavesThePreviewIntactAndTheNextTurnStartsAtTheCompletedSelection() async throws {
        let desktop = WindowSwitchDesktop()
        let switcher = SystemWindowSwitcher(system: desktop, previewPublisher: desktop)
        let first = Task { await switcher.switchWindow(direction: .next) }
        try #require(await eventuallyHolds { await desktop.previewHeld })
        #expect(await switcher.switchWindow(direction: .previous) == .unavailable)
        #expect(desktop.previewVisible)
        desktop.resumePreview()

        #expect(await first.value == .switchedWindow)
        #expect(await switcher.switchWindow(direction: .previous) == .switchedWindow)
        #expect(desktop.previews == [2, 1])
        #expect(desktop.activations == [2, 1])
        #expect(desktop.focusedWindows == [2, 1])
    }

    @Test
    func aHideAlreadyInFlightCannotDismissTheNextSelection() async throws {
        let desktop = WindowSwitchDesktop()
        desktop.delayHide = true
        let switcher = SystemWindowSwitcher(system: desktop, previewPublisher: desktop)
        let first = Task { await switcher.switchWindow(direction: .next) }
        try #require(await eventuallyHolds { await desktop.previewHeld })
        desktop.resumePreview()
        #expect(await first.value == .switchedWindow)
        try #require(await eventuallyHolds { await desktop.hiding })
        #expect(await switcher.switchWindow(direction: .previous) == .switchedWindow)
        #expect(!desktop.hiding)
        #expect(desktop.previewVisible)
        #expect(desktop.previews == [2, 1])
    }

    @Test
    func afterTwoSecondsOfInactivityTheNextTurnUsesTheCurrentWindow() async {
        let desktop = WindowSwitchDesktop()
        let switcher = SystemWindowSwitcher(system: desktop)
        #expect(await switcher.switchWindow(direction: .next) == .switchedWindow)
        desktop.advance(by: .seconds(2))
        #expect(await switcher.switchWindow(direction: .next) == .switchedWindow)
        desktop.advance(by: .milliseconds(2001))
        #expect(await switcher.switchWindow(direction: .next) == .switchedWindow)
        #expect(desktop.focusedWindows == [2, 3, 2])
    }

    enum Invalidation: CaseIterable, Sendable {
        case revoked, changedFrontmostApp, closedWindow, cancelled
    }

    @Test(arguments: Invalidation.allCases)
    func invalidatedPreviewCannotActivateOrFocusItsTarget(_ invalidation: Invalidation) async throws {
        let desktop = WindowSwitchDesktop()
        let switcher = SystemWindowSwitcher(system: desktop, previewPublisher: desktop)
        let turn = Task { await switcher.switchWindow(direction: .next) }
        try #require(await eventuallyHolds { await desktop.previewHeld })
        switch invalidation {
        case .revoked: desktop.permission.withLock { $0 = false }
        case .changedFrontmostApp: desktop.frontmost = 3
        case .closedWindow: desktop.available.withLock { $0 = false }
        case .cancelled: turn.cancel()
        }
        desktop.resumePreview()

        let expected: WindowSwitchOutcome = invalidation == .revoked ? .permissionDenied : .unavailable
        #expect(await turn.value == expected)
        #expect(desktop.activations.isEmpty)
        #expect(desktop.focusedWindows.isEmpty)
        #expect(!desktop.previewVisible)
    }
}

@MainActor
private final class WindowSwitchDesktop: WindowSwitchSystem, WindowSwitchPreviewPort {
    private nonisolated let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    nonisolated let permission = OSAllocatedUnfairLock(initialState: true)
    nonisolated let available = OSAllocatedUnfairLock(initialState: true)
    private nonisolated let focused = OSAllocatedUnfairLock(initialState: [pid_t]())
    private var held: CheckedContinuation<Void, Never>?
    private nonisolated let currentPID = OSAllocatedUnfairLock(initialState: pid_t(1))
    private nonisolated let scanned = DispatchSemaphore(value: 0)
    nonisolated var frontmost: pid_t {
        get { currentPID.withLock { $0 } }
        set { currentPID.withLock { $0 = newValue } }
    }
    var activations: [pid_t] = []
    var previews: [pid_t] = []
    var previewVisible = false
    var delayHide = false
    var hiding = false
    var previewHeld: Bool { held != nil }
    var focusedWindows: [pid_t] { focused.withLock { $0 } }
    nonisolated var now: ContinuousClock.Instant { clock.withLock { $0 } }
    nonisolated var isTrusted: Bool { permission.withLock { $0 } }

    func advance(by duration: Duration) {
        clock.withLock { $0 = $0.advanced(by: duration) }
    }

    func discoveredCandidates() -> Bool {
        scanned.wait(timeout: .now() + 2) == .success
    }

    nonisolated func context() -> WindowSwitchContext {
        // Workspace notifications can lag activation. The next turn still starts at the selected window.
        let applications = [pid_t(1), 2, 3].map { pid in
            WindowSwitchApplication(processIdentifier: pid, bundleIdentifier: nil, localizedName: nil,
                                    launchDate: nil, isVisible: true)
        }
        let pid = frontmost
        return WindowSwitchContext(frontmostProcessIdentifier: pid, currentProcessIdentifier: pid,
                                   applications: applications)
    }

    nonisolated func isCurrent(_ context: WindowSwitchContext, target: WindowSwitchApplication) -> Bool {
        frontmost == context.frontmostProcessIdentifier
    }

    func activate(_ application: WindowSwitchApplication) {
        activations.append(application.processIdentifier)
    }

    nonisolated func globalWindowCandidates(in context: WindowSwitchContext) -> [GlobalWindowCandidate] {
        #expect(!Thread.isMainThread)
        scanned.signal()
        return context.applications.map { app in
            GlobalWindowCandidate(application: app, window: nil, windowNumber: Int(app.processIdentifier),
                                  title: nil, frame: .zero)
        }
    }

    nonisolated func currentCandidateIndex(in candidates: [GlobalWindowCandidate], processIdentifier: pid_t?) -> Int? {
        #expect(!Thread.isMainThread)
        return candidates.firstIndex { $0.processIdentifier == processIdentifier }
    }

    nonisolated func isAvailable(_ candidate: GlobalWindowCandidate) -> Bool {
        #expect(!Thread.isMainThread)
        return available.withLock { $0 }
    }

    nonisolated func focus(candidate: GlobalWindowCandidate) -> Bool {
        #expect(!Thread.isMainThread)
        let pid = candidate.processIdentifier
        focused.withLock { $0.append(pid) }
        return true
    }

    func showWindowSwitchPreview(items: [WindowSwitchPreviewItem], selectedIndex: Int) async {
        previews.append(items[selectedIndex].processIdentifier)
        previewVisible = true
        if previews.count == 1 {
            await withCheckedContinuation { held = $0 }
        }
    }

    func resumePreview() {
        held?.resume()
        held = nil
    }

    func hideWindowSwitchPreview() async {
        if delayHide {
            delayHide = false
            hiding = true
            try? await Task.sleep(for: .seconds(5))
            hiding = false
        }
        previewVisible = false
    }
}
