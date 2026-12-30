import Foundation

/// Recording session failure classification (aligned with the product's "user-visible exception paths").
/// Represents only failures that "terminate the session"; hints with fatal=false (such as WS_AUDIO_IDLE) are not failures and go through the event layer.
/// The "3-tier handling" (silent / needs user / generic) is the Application layer's policy for mapping this enum to actions, and is not expressed here.
public enum SpeechFailure: Error, Sendable, Equatable {
    case networkUnavailable                       // network unavailable → "check network"
    case credentialsUnavailable
    case loginRequired                            // no local login credentials (class A preflight, decided on keyDown) → "please sign in first"
    case connectionFailed                         // connection failed → "retry / see instructions"
    case permissionDenied                         // microphone permission missing → "grant permission" (preparing phase)
    case server(code: String, message: String)    // server business error → mapped by code (i18n key + English log)
    /// finalizing phase never receives the server wrap-up (final/polishDone lost) → "recognition timeout" copy,
    /// but the diagnostic surfaces (log / debug snapshot) keep it distinct from internalError — it is the typical symptom of "polish presumably lost".
    case finalizeTimeout
    case internalError                            // client internal failure (decode, etc.) → generic fallback
    /// The recognition language in Settings is not among the caps languages of the provider that would take the session
    /// (a preflight before connecting; the server would reject the session start) → "change the
    /// language in Settings". The app never picks another language for the user.
    case languageUnsupported(language: String)

    /// Server messages can contain user text. Only the local category and the server's error code are public.
    public var diagnosticName: String {
        switch self {
        case .server(let code, _): "server(code: \(code))"
        case .languageUnsupported: "languageUnsupported"
        case .networkUnavailable: "networkUnavailable"
        case .credentialsUnavailable: "credentialsUnavailable"
        case .loginRequired: "loginRequired"
        case .connectionFailed: "connectionFailed"
        case .permissionDenied: "permissionDenied"
        case .finalizeTimeout: "finalizeTimeout"
        case .internalError: "internalError"
        }
    }

    /// The server judged no speech detected (WS_NO_SPEECH): the failure attribution for an empty recording.
    public var isNoSpeechVerdict: Bool {
        if case .server(let code, _) = self, code == "WS_NO_SPEECH" { return true }
        return false
    }

    /// The backend's quota gate refused the session (`QUOTA_EXHAUSTED`,
    /// docs/modules/VoiceInput/speech-websocket-protocol.md "Errors and timeouts"): the account has no credits left.
    public var isQuotaExhausted: Bool {
        if case .server(let code, _) = self, code == "QUOTA_EXHAUSTED" { return true }
        return false
    }

    public var isLanguageUnsupported: Bool {
        if case .languageUnsupported = self { return true }
        return false
    }
}

public extension SpeechFailure {
    /// The only description of a speech error that may reach the system log: the case and the error code. The
    /// `message` beside a server code is server or plugin text, and an error of an unknown type may quote a response.
    static func logLabel(for error: any Error) -> String {
        switch error {
        case let failure as SpeechFailure:
            return failure.diagnosticName
        case let startError as SpeechSessionStartError:
            if case .server(let code, _) = startError { return "server(code: \(code))" }
            return "\(startError)"
        case let capabilitiesError as SpeechCapabilitiesError:
            if case .server(let code, _) = capabilitiesError { return "server(code: \(code))" }
            return "\(capabilitiesError)"
        case let authError as AuthTokenError:
            return "\(authError)"
        case let rulesError as SceneRulesError:
            if case .server(let code, _) = rulesError { return "server(code: \(code))" }
            return "\(rulesError)"
        default:
            return LogErrorLabel.describe(error)
        }
    }
}
