import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Things the simulated device cannot do.
enum SimulatedDeviceError: Error {
    /// An input command the real device does not support either.
    case unsupportedInputCommand(ScreenInputEventKind)
}

extension SimulatedDevice {
    /// Joystick direction for each arrow key: 123 left, 124 right, 125 down, 126 up.
    public nonisolated static func joystickDirection(keyCode: UInt16) -> ScreenJoystickDirection {
        switch keyCode {
        case 123: .left
        case 124: .right
        case 125: .down
        case 126: .up
        default: .center
        }
    }

    /// The host presses keys on the user's behalf, using the same mapping as the real device's debug keys: up/down are joystick holds, left/right are single clicks, confirm and back are keys.
    /// The same path as the keys in the window: dispatched by the current display mode.
    public func sendInputCommand(_ input: ScreenInputEventKind) async throws {
        switch input {
        case .rotateNext: tapJoystick(.down)
        case .rotatePrevious: tapJoystick(.up)
        case .switchBoardNext: tapJoystick(.right)
        case .switchBoardPrevious: tapJoystick(.left)
        case .pressPrimary: tapKey(.key2Down)
        case .pressSecondary, .dismissSelected: tapKey(.key3Down)
        case .pushToTalkPressed, .pushToTalkReleased:
            throw SimulatedDeviceError.unsupportedInputCommand(input)
        }
    }

    /// A click of a physical key: release edge 80 ms after the press edge.
    func tapKey(_ down: ScreenPhysicalInputKind) {
        sendKey(down)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            sendKey(down.released)
        }
    }

    /// Joystick click: one direction change, return-to-center after 80 ms.
    func tapJoystick(_ direction: ScreenJoystickDirection) {
        sendJoystick(direction)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            sendJoystick(.center)
        }
    }
}

extension ScreenPhysicalInputKind {
    /// The release edge of the same key.
    var released: ScreenPhysicalInputKind {
        switch self {
        case .key1Down: .key1Up
        case .key2Down: .key2Up
        case .key3Down: .key3Up
        case .key1Up, .key2Up, .key3Up: self
        }
    }
}
