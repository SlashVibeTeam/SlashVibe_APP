import Foundation

/// Recognizer events consumed by live dictation and record retry.
/// The cloud returns one transcript. Separate polish events are reserved for engines that offer that stage.
public enum SpeechEvent: Sendable, Equatable {
    case opened(sessionID: String?)                   // session established; sessionId comes from the server's opened, nil = not carried
    case speechStarted                                // first human voice detected
    /// Replace the previous preview. Never commit this text to the target or history.
    case partial(text: String)
    /// Only confirmed recognition can enter the transcript.
    case final(text: String, secondPass: String?)
    case utteranceEnded                               // upstream stream ended, final delivered
    case polishDone(polished: String, changed: Bool, status: VoicePolishStatus, errorCode: String?)  // polish complete (changed=false still sends the original text; status explicitly marks success/failure fallback; errorCode is non-nil only when status=failed — timeout/upstream/no_choices/finalize_fallback (server vocabulary internal/metrics))
    case closed                                       // server wrap-up, client closes WS
    case error(code: String, message: String, fatal: Bool)
}

/// Polish execution status (a direct mapping of the server's polishDone.status).
public enum VoicePolishStatus: String, Sendable, Equatable {
    /// Polish succeeded (changed indicates whether there were changes).
    case ok
    /// Polish failed, and the result falls back to the original text (LLM error / empty response).
    case failed
}
