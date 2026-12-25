import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Concludes a pending TX/RX activation record from what the device runs now. It only reads, through light queries: they
/// open no maintenance session, so the Screen keeps its display session, and nothing is written to the device.
struct MicFirmwareActivationCheck: Sendable {
    enum Verdict: Sendable, Equatable {
        case installed
        case notApplied(MicFirmwareObservation)
        case unknown(reason: String)
    }

    let lightQueries: any DeviceLightMaintenanceSource
    let isVoiceBusy: @Sendable () async -> Bool
    let stableDuration: Duration
    /// How long after the start a stretch that reaches `stableDuration` may still begin; the controller enumerates in
    /// this time.
    let settleTimeout: Duration
    let pollInterval: Duration

    /// Reads nothing while voice is busy.
    func verdict(for record: MicFirmwareActivationRecord) async -> Verdict {
        let latestStart = ContinuousClock.now.advanced(by: settleTimeout)
        var stability = MicFirmwareRevisionStability(duration: stableDuration)
        while true {
            if await isVoiceBusy() { return .unknown(reason: "Voice input is in progress.") }
            let reason: String
            do {
                let observation = try await read(record.image.target)
                if let revision = stability.settledRevision(after: observation) {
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

    private func read(_ target: DeviceFirmwareTarget) async throws -> MicFirmwareObservation {
        // The controller sits on the Screen's USB Host, which starts only at this query; the receiver is on its UART.
        if target == .tx {
            guard try await lightQueries.queryControllerUSBStatus().isReady else {
                throw ControllerUSBCheckError.notConnected
            }
        }
        return try await lightQueries.queryMicFirmwareStatus(target: target)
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
