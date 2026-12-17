import Foundation

/// Joystick direction reported by the device: the high nibble above the low four bits of key positions.
public enum ScreenJoystickDirection: UInt8, Sendable, Equatable, Codable {
    case center = 0
    case left
    case right
    case up
    case down
}

/// One direction change of the joystick: the new direction, and the sampling time of this input state.
public struct ScreenJoystickChange: Sendable, Equatable, Codable {
    public let direction: ScreenJoystickDirection
    public let sampleMilliseconds: UInt32

    public init(direction: ScreenJoystickDirection, sampleMilliseconds: UInt32) {
        self.direction = direction
        self.sampleMilliseconds = sampleMilliseconds
    }
}
