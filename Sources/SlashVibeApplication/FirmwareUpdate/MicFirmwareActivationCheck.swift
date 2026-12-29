import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Concludes a pending TX/RX activation record from what the device runs now, only while that device is known to be the
/// one the image went into: the receiver is inside the Screen the record names, and the controller reports no identity, so
/// its record is never concluded here. It only reads, through light queries: they open no maintenance session, so the
/// Screen keeps its display session, and nothing is written to the device.
///
/// Which Screen is attached comes from the physical Screen's own connection state. The endpoint registry would show the
/// simulated device whenever the Screen is not ready, an update session included.
struct MicFirmwareActivationCheck: Sendable {
    enum Verdict: Sendable, Equatable {
        case installed
        case notApplied(MicFirmwareObservation)
        case unknown(reason: String)
    }

    let lightQueries: any DeviceLightMaintenanceSource
    let physicalScreenState: @Sendable () async -> ScreenConnectionState?
    let isVoiceBusy: @Sendable () async -> Bool
    let stableDuration: Duration
    /// How long after the start a stretch that reaches `stableDuration` may still begin; the receiver reboots in this
    /// time.
    let settleTimeout: Duration
    let pollInterval: Duration

    /// The failed task to show for a record that no read can attribute to the device it was made on; nil for one a read may
    /// conclude, also while no Screen is ready. Reads nothing from the device.
    func unattributable(_ record: MicFirmwareActivationRecord) async -> ScreenFirmwareUpdateFailure? {
        let reason: String
        if record.image.target == .tx {
            reason = "The controller reports no identity, so another controller cannot be told apart."
        } else if record.screenIdentity == nil {
            reason = "The update did not record which Screen it went through."
        } else {
            guard let attached = await physicalScreenState(), attached.phase == .ready,
                  attached.deviceInstanceIdentity != record.screenIdentity else { return nil }
            reason = attached.deviceInstanceIdentity == nil
                ? "The connected Screen reports no identity."
                : "The update went through another Screen than the one connected."
        }
        let error = DeviceFirmwareUpdateError.activationUnattributable(reason)
        return .init(description: error.localizedDescription, requiresReconciliation: false,
                     diagnostic: String(reflecting: error))
    }

    /// An explicit reconcile is decided by the version, except for a record naming another Screen than the connected one.
    func requireRecordedScreen(_ record: MicFirmwareActivationRecord) async throws {
        guard let recorded = record.screenIdentity, await screenIdentity() != recorded else { return }
        throw DeviceFirmwareUpdateError.activationUnattributable(
            "The Screen the update went through is not the one connected.")
    }

    /// Of the Screen on the current connection; nil when there is none or it reports none.
    func screenIdentity() async -> DeviceInstanceIdentity? {
        await physicalScreenState()?.deviceInstanceIdentity
    }

    /// Reads nothing while voice is busy. What was read counts only if voice is still idle and the Screen the record names
    /// is still on the connection it was on before the first read.
    func verdict(for record: MicFirmwareActivationRecord) async -> Verdict {
        let voiceBusy = Verdict.unknown(reason: "Voice input is in progress.")
        guard let binding = await readyBinding(of: record.screenIdentity) else {
            return .unknown(reason: "The Screen the update went through is not ready.")
        }
        let latestStart = ContinuousClock.now.advanced(by: settleTimeout)
        var stability = MicFirmwareRevisionStability(duration: stableDuration)
        while true {
            if await isVoiceBusy() { return voiceBusy }
            let reason: String
            do {
                let observation = try await lightQueries.queryMicFirmwareStatus(target: record.image.target)
                if let revision = stability.settledRevision(after: observation) {
                    if await isVoiceBusy() { return voiceBusy }
                    guard await readyBinding(of: record.screenIdentity) == binding else {
                        return .unknown(reason: "The Screen connection changed during the check.")
                    }
                    return revision == record.image.revision ? .installed : .notApplied(observation)
                }
                reason = String(reflecting: observation)
            } catch {
                stability.settledRevision(after: nil)
                reason = String(reflecting: error)
            }
            guard (stability.since ?? .now) <= latestStart else { return .unknown(reason: reason) }
            do { try await Task.sleep(for: pollInterval) } catch { return .unknown(reason: String(reflecting: error)) }
        }
    }

    /// The connection on which the named Screen is ready.
    private func readyBinding(of screen: DeviceInstanceIdentity?) async -> EndpointBindingGeneration? {
        guard let screen, let attached = await physicalScreenState(), attached.phase == .ready,
              attached.deviceInstanceIdentity == screen else { return nil }
        return attached.bindingGeneration
    }
}

/// A revision has settled once the device has reported it, idle and non-zero, for `duration` without interruption.
struct MicFirmwareRevisionStability {
    private let duration: Duration
    private var revision: UInt32 = 0
    /// Start of the stretch under way; nil while there is none.
    private(set) var since: ContinuousClock.Instant?

    init(duration: Duration) { self.duration = duration }

    /// `observation` is nil for a read that failed. Returns the revision once it has settled.
    @discardableResult
    mutating func settledRevision(after observation: MicFirmwareObservation?) -> UInt32? {
        guard let observation, observation.isRunning, observation.revision != 0 else {
            since = nil
            return nil
        }
        let start = observation.revision == revision ? since ?? .now : .now
        revision = observation.revision
        since = start
        return start.duration(to: .now) >= duration ? revision : nil
    }
}
