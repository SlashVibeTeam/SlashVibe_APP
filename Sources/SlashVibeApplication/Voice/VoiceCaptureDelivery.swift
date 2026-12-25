/// Where the text of one recording is delivered.
public enum VoiceCaptureDelivery: Sendable, Equatable {
    /// Paste or write into the currently focused input box, and count usage and records as ordinary dictation.
    case focusedInput
    /// Preview in the practice editor only, without history, usage or host delivery.
    case tutorialPreview
    /// Return to the Screen's Other row: no paste is published, no polish requested, and no history or usage written.
    case screenOther
}

public enum VoiceCaptureStartError: Error, Sendable, Equatable {
    case inactive
    case busy
}
