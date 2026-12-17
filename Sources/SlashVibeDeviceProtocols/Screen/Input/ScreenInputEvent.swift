import Foundation

public enum ScreenInputEventKind: String, Sendable, Equatable, Codable {
    case rotateNext
    case rotatePrevious
    case pressPrimary
    case pressSecondary
    case dismissSelected
    case pushToTalkPressed
    case pushToTalkReleased
    case switchBoardNext
    case switchBoardPrevious
}

public enum ScreenPhysicalInputKind: String, Sendable, Equatable, Codable {
    case key1Down
    case key1Up
    case key2Down
    case key2Up
    case key3Down
    case key3Up
}

/// One press or release of a controller key.
public struct ScreenInputEvent: Sendable, Equatable, Codable {
    public let kind: ScreenPhysicalInputKind
    /// Sequence number of the key edge, incremented within one connection generation by the device runtime and wrapping within 256.
    /// Two adjacent events of the same key necessarily differ, and key handling uses this to recognize a new press.
    public let sequence: UInt8
    /// The sampling time the device assigned to this input state.
    public let sampleMilliseconds: UInt32
    /// The task the device bound to this press. Present only for KEY1 presses with a task target.
    public let target: USBInputReport.Target?
    /// The dictation candidate provided by this KEY1 press when focus is on the Other option.
    public let otherCandidate: USBInputReport.OtherCandidate?

    public init(
        kind: ScreenPhysicalInputKind,
        sequence: UInt8,
        sampleMilliseconds: UInt32,
        target: USBInputReport.Target? = nil,
        otherCandidate: USBInputReport.OtherCandidate? = nil
    ) {
        self.kind = kind
        self.sequence = sequence
        self.sampleMilliseconds = sampleMilliseconds
        self.target = target
        self.otherCandidate = otherCandidate
    }
}
