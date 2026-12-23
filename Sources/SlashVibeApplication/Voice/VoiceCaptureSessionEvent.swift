import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Internal events of a single-session state machine (the sole input after transitions are consolidated).
///
/// External inputs (keyDown/keyUp/overlayStop/overlayCancel) and internal async receipts
/// (permission, capture, caps, handshake, audio pump, server events, timeouts) are all normalized into this event set,
/// and `transition(from:)` uniformly handles state checks, side-effect orchestration, snapshot commit,
/// completion emission, timer cancel/start and generation advance.
enum VoiceCaptureSessionEvent {
    case keyDown(source: PhysicalControlSourceKind)
    case keyUp
    case overlayStop
    case overlayCancel

    case permissionDenied
    case captureStartFailed
    case capsLoaded
    case capsFailed(Error)
    case sessionStarted(client: any SpeechSessionClient, endRequestedBeforeReady: Bool)
    case sessionStreamMissing
    case sessionStartFailed(Error)
    case latchTimerFired
    case audioPumpEnded

    case serverFinal(text: String)
    case serverPolishDone(polished: String, changed: Bool, status: VoicePolishStatus, errorCode: String?)
    case serverError(code: String, message: String, fatal: Bool)
    case serverClosed
    case serverStreamEnded

    case maxSessionDeadline
    case settleTimeout
    case recoveryTimeout
    /// The network path stays unsatisfied during finalizing (confirmed by dead-link probing). A hint signal: only speeds up
    /// a settlement that is going to fail anyway; takes no part in any transition in the recording phase.
    case linkUnsatisfied
}
