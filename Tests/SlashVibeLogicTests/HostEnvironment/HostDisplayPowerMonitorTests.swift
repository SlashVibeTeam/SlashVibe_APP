import SlashVibeDeviceProtocols
import AppKit
import os
import Testing
@testable import SlashVibeInfrastructure
@testable import SlashVibeDomain

@Suite
@MainActor
struct HostDisplayPowerMonitorTests {

    @Test
    func allOnlineDisplaysMustSleepBeforeHostIsConsideredAsleep() throws {
        #expect(try HostDisplayPowerMonitor.aggregate([true, true]) == .asleep)
        #expect(try HostDisplayPowerMonitor.aggregate([true, false]) == .awake)
        #expect(try HostDisplayPowerMonitor.aggregate([false]) == .awake)
        #expect(throws: HostDisplayPowerMonitorError.noOnlineDisplays) {
            try HostDisplayPowerMonitor.aggregate([])
        }
    }

    @Test
    func powerNotificationsCannotBeLostToAStaleCoreGraphicsRead() async {
        let workspace = NotificationCenter()
        let application = NotificationCenter()
        let current = OSAllocatedUnfairLock(initialState: HostDisplayPowerState.awake)
        let input = DisplayTopologyTestInput(displays: [:])
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: application, readState: { current.withLock { $0 } },
            onChange: { input.receive($0) })
        monitor.start()
        defer { monitor.stop() }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        await drainNotifications()
        #expect(monitor.state == .asleep)
        #expect(input.delivered == [.awake, .asleep])
        current.withLock { $0 = .asleep }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await drainNotifications()
        #expect(monitor.state == .awake)
        #expect(input.delivered == [.awake, .asleep, .awake])
    }

    @Test
    func aBackgroundNotificationCommitsSleepBeforeTheNextRedraw() async throws {
        let workspace = NotificationCenter()
        let input = DisplayTopologyTestInput(displays: [:])
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: NotificationCenter(), readState: { .awake }, onChange: { input.receive($0) })
        monitor.start()
        let sleepNotification = NSWorkspace.screensDidSleepNotification
        let completed = DispatchSemaphore(value: 0)
        let result = Task.detached {
            defer { completed.signal() }
            workspace.post(name: sleepNotification, object: nil)
            return monitor.state
        }
        try #require(receivedWhileBusy(completed))
        #expect(await result.value == .asleep)
        #expect(input.delivered == [.awake, .asleep])

        monitor.stop()
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(input.delivered == [.awake, .asleep])
        #expect(monitor.state == .asleep)
    }

    @Test
    func addedAwakeDisplayReconcilesEarlierSleepWithoutAnotherPowerNotification() async throws {
        let workspace = NotificationCenter(), application = NotificationCenter()
        let input = DisplayTopologyTestInput(displays: [1: false])
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: application,
            readState: { try HostDisplayPowerMonitor.aggregate(Array(input.displays.values)) },
            readDisplayIDs: { Set(input.displays.keys) }, reconciliationInterval: .milliseconds(10), onChange: { input.receive($0) })
        monitor.start()
        defer { monitor.stop() }
        input.displays[1] = true
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        input.displays[2] = false
        application.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(700))
        #expect(input.delivered == [.awake, .asleep, .awake])
    }

    @Test
    func removingOnlyAwakeDisplayReconcilesWithoutAnotherPowerNotification() async throws {
        let workspace = NotificationCenter(), application = NotificationCenter()
        let input = DisplayTopologyTestInput(displays: [1: false, 2: true])
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: application,
            readState: { try HostDisplayPowerMonitor.aggregate(Array(input.displays.values)) },
            readDisplayIDs: { Set(input.displays.keys) }, reconciliationInterval: .milliseconds(10), onChange: { input.receive($0) })
        monitor.start()
        defer { monitor.stop() }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        input.displays.removeValue(forKey: 1)
        application.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(700))
        #expect(input.delivered == [.awake, .asleep])
    }

    @Test
    func unavailableTopologyCannotOverridePowerNotification() async throws {
        let workspace = NotificationCenter(), application = NotificationCenter()
        let input = DisplayTopologyTestInput(displays: [1: false])
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: application,
            readState: { try HostDisplayPowerMonitor.aggregate(Array(input.displays.values)) },
            readDisplayIDs: {
                guard input.topologyAvailable else { throw HostDisplayPowerMonitorError.noOnlineDisplays }
                return Set(input.displays.keys)
            }, reconciliationInterval: .milliseconds(10), onChange: { input.receive($0) })
        monitor.start()
        defer { monitor.stop() }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        input.displays[2] = false
        input.topologyAvailable = false
        application.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(700))
        #expect(input.delivered == [.awake, .asleep])
        input.topologyAvailable = true
        application.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(700))
        #expect(input.delivered == [.awake, .asleep, .awake])
    }

    @Test
    func samplingContinuesWhilePresentationIsBusyAndWakeRevokesAnOlderRead() async throws {
        let workspace = NotificationCenter()
        let input = DisplayTopologyTestInput(displays: [1: false, 2: false])
        let sampling = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let probe = OSAllocatedUnfairLock(initialState: false)
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: NotificationCenter(),
            readState: {
                if probe.withLock({ $0 }) {
                    sampling.signal()
                    _ = release.wait(timeout: .now() + 3)
                    return .asleep
                }
                return .awake
            },
            readDisplayIDs: { Set(input.displays.keys) },
            reconciliationInterval: .milliseconds(10), reconciliationSamples: 2,
            onChange: { input.receive($0) })
        monitor.start()
        defer { monitor.stop() }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        // The first sample alone cannot commit sleep. Revoke the second while it is still in flight.
        probe.withLock { $0 = true }
        let first = receivedWhileBusy(sampling)
        release.signal()
        let second = receivedWhileBusy(sampling)
        probe.withLock { $0 = false }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        release.signal()
        #expect(first && second)
        await drainNotifications()
        #expect(input.delivered == [.awake])
    }

    private func receivedWhileBusy(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 2) == .success
    }

    private func drainNotifications() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

private final class DisplayTopologyTestInput: Sendable {
    private let topology: OSAllocatedUnfairLock<[UInt32: Bool]>
    private let available = OSAllocatedUnfairLock(initialState: true)
    private let values = OSAllocatedUnfairLock(initialState: [HostDisplayPowerState]())

    init(displays: [UInt32: Bool]) { topology = OSAllocatedUnfairLock(initialState: displays) }

    var displays: [UInt32: Bool] {
        get { topology.withLock { $0 } }
        set { topology.withLock { $0 = newValue } }
    }

    var topologyAvailable: Bool {
        get { available.withLock { $0 } }
        set { available.withLock { $0 = newValue } }
    }

    var delivered: [HostDisplayPowerState] { values.withLock { $0 } }
    func receive(_ value: HostDisplayPowerState) { values.withLock { $0.append(value) } }
}
