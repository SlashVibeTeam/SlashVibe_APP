import AppKit
import CoreGraphics
import OSLog
import SlashVibeDomain
import SlashVibeDeviceProtocols

public enum HostDisplayPowerMonitorError: Error, Equatable, Sendable {
    case displayQueryFailed(Int32)
    case noOnlineDisplays
}

/// Notifications and sample commits are synchronous, ordered turns on this
/// monitor's queue. Sampling and sleeping run outside it and recheck the operation
/// on return. A receiver may read the committed state or stop monitoring inline.
public final class HostDisplayPowerMonitor: @unchecked Sendable {
    private let events = DispatchQueue(label: "com.slashvibe.host-display-power")
    private let onEvents = DispatchSpecificKey<Void>()
    private var committed: HostDisplayPowerState?
    public var state: HostDisplayPowerState? { ordered { committed } }

    private struct Observation {
        let center: NotificationCenter
        let token: any NSObjectProtocol
    }

    private static let logger = Logger(subsystem: LogSubsystem.identifier, category: "displayPower")
    private let workspaceNotifications: NotificationCenter
    private let applicationNotifications: NotificationCenter
    private let readState: @Sendable () throws -> HostDisplayPowerState
    private let readDisplayIDs: @Sendable () throws -> Set<CGDirectDisplayID>?
    private let reconciliationInterval: Duration
    private let reconciliationSamples: Int
    private let onChange: @Sendable (HostDisplayPowerState) -> Void
    private var observations: [Observation] = []
    private var workspacePowerState: HostDisplayPowerState?
    private var displayIDs: Set<CGDirectDisplayID>?
    private var reconciliation: (id: UUID, task: Task<Void, Never>)?
    private var session = UUID()

    public convenience init(onChange: @escaping @Sendable (HostDisplayPowerState) -> Void) {
        self.init(
            workspaceNotifications: NSWorkspace.shared.notificationCenter,
            applicationNotifications: .default,
            readState: { try Self.readSystemState() },
            readDisplayIDs: { try Self.readOnlineDisplayIDs() },
            onChange: onChange
        )
    }

    init(
        workspaceNotifications: NotificationCenter,
        applicationNotifications: NotificationCenter,
        readState: @escaping @Sendable () throws -> HostDisplayPowerState,
        readDisplayIDs: @escaping @Sendable () throws -> Set<CGDirectDisplayID>? = { nil },
        reconciliationInterval: Duration = .milliseconds(250),
        reconciliationSamples: Int = 12,
        onChange: @escaping @Sendable (HostDisplayPowerState) -> Void
    ) {
        self.workspaceNotifications = workspaceNotifications
        self.applicationNotifications = applicationNotifications
        self.readState = readState
        self.readDisplayIDs = readDisplayIDs
        self.reconciliationInterval = reconciliationInterval
        self.reconciliationSamples = reconciliationSamples
        self.onChange = onChange
        events.setSpecific(key: onEvents, value: ())
    }

    private func ordered<T>(_ action: () -> T) -> T {
        if DispatchQueue.getSpecific(key: onEvents) != nil { return action() }
        return events.sync(execute: action)
    }

    public func start() {
        ordered {
            guard observations.isEmpty else { return }
            do { displayIDs = try readDisplayIDs() }
            catch { Self.logger.error("Cannot read initial display topology: \(String(describing: error), privacy: .public)") }
            observe(NSWorkspace.screensDidSleepNotification, center: workspaceNotifications, powerState: .asleep)
            observe(NSWorkspace.screensDidWakeNotification, center: workspaceNotifications, powerState: .awake)
            observe(NSApplication.didChangeScreenParametersNotification, center: applicationNotifications)
            refresh(source: "start")
        }
    }

    public func stop() {
        ordered {
            session = UUID()
            for observation in observations { observation.center.removeObserver(observation.token) }
            observations.removeAll()
            cancelReconciliation()
            workspacePowerState = nil
            displayIDs = nil
        }
    }

    deinit {
        reconciliation?.task.cancel()
        for observation in observations { observation.center.removeObserver(observation.token) }
    }

    private func observe(_ name: Notification.Name, center: NotificationCenter,
                         powerState: HostDisplayPowerState? = nil) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self, session] _ in
            guard let self else { return }
            self.ordered {
                guard self.session == session else { return }
                Self.logger.notice("Host display notification name=\(name.rawValue, privacy: .public)")
                if let powerState {
                    self.handlePowerNotification(powerState, source: name.rawValue)
                } else {
                    self.screenConfigurationChanged(source: name.rawValue)
                }
            }
        }
        observations.append(Observation(center: center, token: token))
    }

    private func cancelReconciliation() {
        reconciliation?.task.cancel()
        reconciliation = nil
    }

    private func handlePowerNotification(_ powerState: HostDisplayPowerState, source: String) {
        cancelReconciliation()
        workspacePowerState = powerState
        do {
            guard let current = try readDisplayIDs() else {
                publish(powerState, source: source)
                return
            }
            let topologyChanged = displayIDs != nil && displayIDs != current
            displayIDs = current
            if powerState == .awake { publish(.awake, source: source) }
            if current.count == 1 && !topologyChanged {
                publish(powerState, source: source)
                scheduleReconciliation(source: source, expectedIDs: current, waitForTopologyChange: true)
            } else {
                scheduleReconciliation(source: source, expectedIDs: current)
            }
        } catch {
            Self.logger.error("Cannot read host display topology: \(String(describing: error), privacy: .public)")
            if powerState == .awake { publish(.awake, source: source) }
            scheduleReconciliation(source: source, expectedIDs: displayIDs)
        }
    }

    private func screenConfigurationChanged(source: String) {
        do {
            guard let current = try readDisplayIDs() else {
                refresh(source: source)
                return
            }
            let previous = displayIDs
            // A workspace transition takes precedence until topology settles.
            // A synchronous power query cannot change that decision.
            if workspacePowerState == nil, previous == nil || current == previous { refresh(source: source) }
            if reconciliation == nil {
                displayIDs = current
                scheduleReconciliation(source: source, expectedIDs: current,
                    waitForTopologyChange: current == previous && workspacePowerState != nil && current.count == 1)
            }
        } catch {
            Self.logger.error("Cannot read host display topology: \(String(describing: error), privacy: .public)")
            if reconciliation == nil {
                scheduleReconciliation(source: source, expectedIDs: displayIDs,
                    waitForTopologyChange: workspacePowerState != nil && displayIDs?.count == 1)
            }
        }
    }

    private func scheduleReconciliation(source: String, expectedIDs: Set<CGDirectDisplayID>?,
                                        waitForTopologyChange: Bool = false) {
        guard !observations.isEmpty else { return }
        cancelReconciliation()
        let operationID = UUID()
        let task = sampleTopology(
            source: source, expectedIDs: expectedIDs, waitForTopologyChange: waitForTopologyChange,
            operationID: operationID
        )
        reconciliation = (operationID, task)
    }

    /// Only the topology at the notification edge must be read synchronously. Repeated CoreGraphics
    /// queries and the stability window can progress while AppKit is busy.
    private func sampleTopology(
        source: String, expectedIDs: Set<CGDirectDisplayID>?, waitForTopologyChange: Bool,
        operationID: UUID
    ) -> Task<Void, Never> {
        let interval = reconciliationInterval
        let sampleLimit = reconciliationSamples
        return Task { [weak self, readDisplayIDs, readState] in
            var ids = expectedIDs
            var changed = !waitForTopologyChange
            var previousSample: HostDisplayPowerState?
            var sampleCount = 0
            while true {
                let delay = sampleCount < sampleLimit ? interval : interval * 4
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                do {
                    guard let before = try readDisplayIDs() else {
                        self?.commitSample(operationID) { $0.reconciliation = nil }
                        return
                    }
                    if before != ids {
                        ids = before
                        self?.commitSample(operationID) { $0.displayIDs = before }
                        changed = true
                        previousSample = nil
                        sampleCount = 0
                    }
                    guard changed else {
                        sampleCount = min(sampleCount + 1, sampleLimit)
                        continue
                    }
                    guard !Task.isCancelled else { return }
                    let sampled = try readState()
                    guard !Task.isCancelled else { return }
                    guard try readDisplayIDs() == before else {
                        previousSample = nil
                        continue
                    }
                    let stable = sampled == previousSample
                    previousSample = sampled
                    sampleCount = min(sampleCount + 1, sampleLimit)
                    guard sampleCount >= sampleLimit, stable else { continue }
                    self?.commitSample(operationID) { monitor in
                        monitor.workspacePowerState = nil
                        monitor.publish(sampled, source: source)
                    }
                } catch {
                    previousSample = nil
                    Self.logger.error("Cannot reconcile host display topology: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    private func commitSample(_ id: UUID, _ apply: (HostDisplayPowerMonitor) -> Void) {
        ordered {
            guard reconciliation?.id == id else { return }
            apply(self)
        }
    }

    private func refresh(source: String) {
        guard !observations.isEmpty else { return }
        do {
            let current = try readState()
            // The dedicated power notification expresses a transition that has already happened; a topology query must not undo it with a stale reading.
            if let workspacePowerState {
                if current != workspacePowerState {
                    Self.logger.notice("Host display query differs source=\(source, privacy: .public) sampled=\(current.rawValue, privacy: .public) workspace=\(workspacePowerState.rawValue, privacy: .public)")
                }
                return
            }
            publish(current, source: source)
        } catch {
            Self.logger.error("Cannot read host display power: \(String(describing: error), privacy: .public)")
        }
    }

    private func publish(_ current: HostDisplayPowerState, source: String) {
        guard committed != current else { return }
        committed = current
        Self.logger.notice("Host display power state=\(current.rawValue, privacy: .public) source=\(source, privacy: .public)")
        onChange(current)
    }

    static func aggregate(_ sleepingDisplays: [Bool]) throws -> HostDisplayPowerState {
        guard !sleepingDisplays.isEmpty else { throw HostDisplayPowerMonitorError.noOnlineDisplays }
        return sleepingDisplays.allSatisfy { $0 } ? .asleep : .awake
    }

    private static func readOnlineDisplayIDs() throws -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        let countResult = CGGetOnlineDisplayList(0, nil, &count)
        guard countResult == .success else {
            throw HostDisplayPowerMonitorError.displayQueryFailed(countResult.rawValue)
        }
        guard count > 0 else { throw HostDisplayPowerMonitorError.noOnlineDisplays }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let listResult = CGGetOnlineDisplayList(count, &displays, &count)
        guard listResult == .success else {
            throw HostDisplayPowerMonitorError.displayQueryFailed(listResult.rawValue)
        }
        guard count > 0 else { throw HostDisplayPowerMonitorError.noOnlineDisplays }
        return Set(displays.prefix(Int(count)))
    }

    private static func readSystemState() throws -> HostDisplayPowerState {
        let displays = try readOnlineDisplayIDs()
        return try aggregate(displays.map { CGDisplayIsAsleep($0) != 0 })
    }
}
