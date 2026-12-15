import Foundation
import SlashVibeDeviceProtocols

/// Firmware rendering library capabilities borrowed by the simulated device screen: mirror session on/off, feeding snapshot transactions, reading intents, and delivering physical input.
/// Only the device's vocabulary is spoken here (physical key edges, joystick directions); what a key means on a dashboard page and what format an intent has
/// are converted by the adapter (`DeviceFirmwareRenderer`) according to the firmware.
@MainActor
public protocol DeviceMirrorRenderer: AnyObject {
    var ownsWaitingKeys: Bool { get }
    var otherDictationActive: Bool { get }
    func rejectWaitingAction(_ result: USBUserActionResult)
    /// A nil report on Waiting blocks the press, so it cannot become a generic paste.
    func waitingVoicePress(sampleMilliseconds: UInt32) -> USBInputReport?
    func receiveOtherDictation(_ result: USBOtherDictationResult) -> Bool
    /// Open the device mirror session: the receiver's channel and session reset; the next one must be a full snapshot.
    func beginDeviceMirrorSession()
    /// Reset the device mirror session: the rendering library returns to the JSON channel, which takes effect for the Settings page preview picture.
    func resetDeviceMirrorSession()
    /// Feed a V6 snapshot transaction; returns whether the rendering library accepted it.
    func submit(downlink payload: Data, frameSequence: UInt64) -> Bool
    /// Fetch one firmware intent (open a session, answer a pending question), already a device-semantic interaction; nil when there is none.
    func takeIntent() -> ScreenSemanticInteractionAction?
    /// Whether the firmware is currently on the detail page, and the detail page's task (0 = none).
    func isShowingDetail() -> Bool
    func focusedTaskID() -> UInt64
    /// The dashboard page receives one physical key edge from the device; a key edge the page does not consume has no effect.
    func key(_ kind: ScreenPhysicalInputKind)
    /// The dashboard page receives one joystick direction change from the device; return-to-center counts as one too.
    func joystick(_ direction: ScreenJoystickDirection)
}

public extension DeviceMirrorRenderer {
    var ownsWaitingKeys: Bool { false }
    var otherDictationActive: Bool { false }
    func rejectWaitingAction(_ result: USBUserActionResult) {}
    func waitingVoicePress(sampleMilliseconds: UInt32) -> USBInputReport? { nil }
    func receiveOtherDictation(_ result: USBOtherDictationResult) -> Bool { false }
}
