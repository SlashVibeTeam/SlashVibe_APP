import Foundation
import SlashVibeDomain

/// Where the text of one recording is delivered.
public enum VoiceCaptureDelivery: Sendable, Equatable {
    /// Paste or write into the currently focused input box, and count usage and records as ordinary dictation.
    case focusedInput
    /// Return to the Screen's Other row: no paste is published, no polish requested, and no history or usage written.
    case screenOther
}

/// Each ID controls one take. The owner receives its terminal result once, after
/// the reservation is released. Hand off any slow work outside the callback.
public protocol VoiceCapturePort: AnyObject, Sendable {
    /// A caller can defer startup until the end of its input turn with `#isolation`.
    /// Pass nil for immediate scheduling on the capture actor.
    func beginCapture(
        source: PhysicalControlSourceKind,
        delivery: VoiceCaptureDelivery,
        isolation: isolated (any Actor)?,
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> UUID
    func repeatCapturePress(id: UUID)
    func releaseCapture(id: UUID)
    func endCapture(id: UUID)
    func cancelCapture(id: UUID)
    func interruptCapture(id: UUID)
}

public enum VoiceCaptureStartError: Error, Sendable, Equatable {
    case inactive
    case busy
}
