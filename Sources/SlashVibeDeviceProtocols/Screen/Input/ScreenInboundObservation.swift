import Foundation

public enum ScreenInboundEvent: Sendable, Equatable, Codable {
    /// The device's TX battery sample changed.
    case txBattery(USBTXBattery)
    case navigationState(DisplayNavigationState)
    /// One press or release of a controller key.
    case physicalInput(ScreenInputEvent)
    /// Joystick direction change; returning to center is also a change.
    case joystickDirection(ScreenJoystickChange)
    /// The device's requirement for host session scrolling.
    case hostScroll(HostScrollDirective)
    /// Input state is no longer continuous: the source became invalid, or the device gave a new baseline. Keys held before, directions deflected and scrolling in progress
    /// are all no longer valid; this is not the user letting go.
    case inputStateInvalidated
    /// The press edge of KEY4. KEY4 is consumed by the host (switching the display source), not forwarded to plugins, and does not enter the host key mapping;
    /// it is produced in both display modes.
    case sourceSwitchRequested(sampledMilliseconds: UInt32)
    case semanticInteraction(ScreenSemanticInteractionAction)
}

public struct ScreenInboundObservation: Sendable, Equatable, Codable {
    public let event: ScreenInboundEvent
    public let bindingGeneration: EndpointBindingGeneration

    public init(
        event: ScreenInboundEvent,
        bindingGeneration: EndpointBindingGeneration
    ) {
        self.event = event
        self.bindingGeneration = bindingGeneration
    }
}
