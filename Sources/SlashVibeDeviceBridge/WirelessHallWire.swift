import Foundation

// Wire DTOs private to slashvibe-device-bridge; they do not depend on SlashVibeDomain.framework and do not
// compile Domain sources. Compatibility with Domain is pinned by
// Tests/SlashVibeTests/Device/FirmwareUpdate/Integration/ScreenFirmwareUpdateOTACommandTests.swift.

struct WirelessHallObservation: Sendable, Equatable, Codable {
    enum State: UInt8, Sendable, Codable { case disabled, idle, capturing, saving, ready, failed }
    enum Result: UInt8, Sendable, Codable { case ok, notEnabled, invalid, busy, noSample, timeout, cancelled, storage }
    enum Position: UInt8, Sendable, Codable { case unknown, open, closed }
    let state: State
    let result: Result
    let calibrated: Bool
    let sampleValid: Bool
    let position: Position
    let remote: WirelessHallRemoteReading?
    var isActive: Bool { state == .capturing || state == .saving }

    init(state: State, result: Result, calibrated: Bool, sampleValid: Bool, position: Position, remote: WirelessHallRemoteReading? = nil) {
        self.state = state; self.result = result; self.calibrated = calibrated
        self.sampleValid = sampleValid; self.position = position; self.remote = remote
    }
}

enum WirelessHallCalibrationError: Error, Sendable, Equatable, Codable {
    case busy, unresolvedActivation, unsupported, invalidResponse, timeout, disconnected
    case deviceRejected(WirelessHallObservation.Result)
    case transport(String)
}

struct WirelessHallCalibrationSnapshot: Sendable, Equatable, Codable {
    enum Phase: String, Sendable, Codable { case idle, checking, preparing, running, cancelling, succeeded, settingsSaved, cancelled, failed, outcomeUnknown }
    var phase: Phase = .idle
    var observation: WirelessHallObservation?
    var capture: WirelessHallCapture?
    var failure: WirelessHallCalibrationError?
    var isWorking: Bool { [.checking, .preparing, .running, .cancelling].contains(phase) }
    init() {}
}

/// Integer mV only; 0xffff means invalid, never zero volts.
/// Kept in sync with WirelessHallRemoteReading in SlashVibeDomain (an independent copy of the wire contract).
struct WirelessHallRemoteReading: Sendable, Equatable, Codable {
    /// flags bit layout: bits 0-2 mirror state, 3 baseline valid, 4 mirrors sampleValid, 5-6 mirror position,
    /// 8 LED, 9 STREAM, 10 measurement valid; bit 7 and 11-15 are reserved, and any of them appearing in a response invalidates it entirely.
    enum Flags {
        static let stateMask: UInt16 = 0x7
        static let baselineValidMask: UInt16 = 0x8
        static let sampleValidMask: UInt16 = 0x10
        static let positionMask: UInt16 = 0x3 << 5
        static let ledMask: UInt16 = 0x100
        static let streamMask: UInt16 = 0x200
        static let measurementValidMask: UInt16 = 0x400
        static let definedMask: UInt16 =
            stateMask | baselineValidMask | sampleValidMask | positionMask | ledMask | streamMask | measurementValidMask
        static let reservedMask: UInt16 = ~definedMask
    }
    let flags: UInt16
    let normalizedMV: UInt16
    let baselineMV: UInt16
    let rangeMV: UInt16
    let physicalMV: UInt16
    let rawADC: UInt16
    let supplyMV: UInt16
    let sampleSequence: UInt8
    let deviceTimeMS: UInt32
    let receivedMS: UInt32
    let ageMS: UInt32
    var ledEnabled: Bool { flags & Flags.ledMask != 0 }
    var streamEnabled: Bool { flags & Flags.streamMask != 0 }
    var measurementValid: Bool {
        flags & Flags.measurementValidMask != 0
            && normalizedMV != 0xffff && physicalMV != 0xffff && rawADC != 0xffff && supplyMV != 0xffff
    }
    var deviationMV: Int? { flags & Flags.baselineValidMask != 0 && measurementValid ? abs(Int(normalizedMV) - Int(baselineMV)) : nil }
    var lowerMV: Int? { flags & Flags.baselineValidMask != 0 ? max(0, Int(baselineMV) - Int(rangeMV)) : nil }
    var upperMV: Int? { flags & Flags.baselineValidMask != 0 ? min(3300, Int(baselineMV) + Int(rangeMV)) : nil }
    init(flags: UInt16, normalizedMV: UInt16, baselineMV: UInt16, rangeMV: UInt16,
                physicalMV: UInt16, rawADC: UInt16, supplyMV: UInt16, sampleSequence: UInt8 = 0,
                deviceTimeMS: UInt32 = 0, receivedMS: UInt32 = 0, ageMS: UInt32 = 0) {
        self.flags = flags; self.normalizedMV = normalizedMV; self.baselineMV = baselineMV; self.rangeMV = rangeMV
        self.physicalMV = physicalMV; self.rawADC = rawADC; self.supplyMV = supplyMV
        self.sampleSequence = sampleSequence; self.deviceTimeMS = deviceTimeMS; self.receivedMS = receivedMS; self.ageMS = ageMS
    }
}
enum WirelessHallCondition: String, Sendable, Codable, CaseIterable {
    case transition, dockedClosed = "docked_closed", dockedOpen = "docked_open"
    case detachedClosed = "detached_closed", detachedOpen = "detached_open"
}
struct WirelessHallCaptureRecord: Sendable, Equatable, Codable {
    let hostReceivedAt: Date
    let condition: WirelessHallCondition
    let observation: WirelessHallObservation
    init(hostReceivedAt: Date, condition: WirelessHallCondition, observation: WirelessHallObservation) {
        self.hostReceivedAt = hostReceivedAt; self.condition = condition; self.observation = observation
    }
}
/// Kept in sync with WirelessHallCapture in SlashVibeDomain (an independent copy of the wire contract).
struct WirelessHallCapture: Sendable, Equatable, Codable {
    enum Limits {
        static let maxDurationSeconds = 120
        static let maxRecords = 2048
    }
    var active = false
    var condition: WirelessHallCondition = .transition
    var records: [WirelessHallCaptureRecord] = []
    var originalStreamEnabled: Bool?
    var restorationConfirmed = false
    var streamInterrupted = false
    var stale = true
    var startedAt = Date()
    init() {}
}
