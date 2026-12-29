/// Physical gestures and the one shared microphone have a common serialization
/// boundary. Presentation, target activation and clipboard access remain independent.
@globalActor
public actor VoiceCaptureActor {
    public static let shared = VoiceCaptureActor()
}
