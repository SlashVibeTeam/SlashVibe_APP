import Foundation
import SlashVibeDomain

/// Why the Codex trust step is incomplete (install succeeded; the UI shows an amber "Confirm trust" row).
public enum CodexTrustPendingReason: Sendable, Equatable {
    /// The codex executable was not found; the version gate cannot run.
    case codexBinaryMissing
    /// codex was found but the `--version` output cannot be parsed into a version (output form changed, raw snippet carried in the case).
    case codexVersionUnparsable(String)
    /// Version is outside the known trusted range; the hash algorithm is not guaranteed correct.
    case unsupportedCodexVersion(String)
    /// Trust entry write failed (read / write / parse problem).
    case trustWriteFailed

    /// Reason text written into the hook manifest (the cause can be identified by reading the on-disk file); its presence means trust is pending.
    public var diagnosticText: String {
        switch self {
        case .codexBinaryMissing: return "codexBinaryMissing"
        case .codexVersionUnparsable(let snippet): return "codexVersionUnparsable(\(snippet))"
        case .unsupportedCodexVersion(let version): return "unsupportedCodexVersion(\(version))"
        case .trustWriteFailed: return "trustWriteFailed"
        }
    }

    /// The system log's form of `diagnosticText`: the unparsed `--version` output is third-party text and stays out.
    public var logLabel: String {
        if case .codexVersionUnparsable = self { return "codexVersionUnparsable" }
        return diagnosticText
    }

    /// The system log's words for a trust step that failed with `error`. A failed write names its cause: a trust writer
    /// error carries only this app's own names, while a file error's text quotes the user's path.
    public func logLabel(for error: any Error) -> String {
        guard self == .trustWriteFailed else { return logLabel }
        return error is CodexHookTrustWriter.TrustError ? "\(error)" : LogErrorLabel.describe(error)
    }
}
