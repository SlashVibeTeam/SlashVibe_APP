import Foundation

/// Reason a provider adapter rejects a whole frame. The raw payload does not enter this type or diagnostics;
/// only the frameID and a readable reason are recorded, so the ingress layer can log them and drop the frame.
public struct HookAdapterRejection: Error, Equatable, Sendable {
    public let frameID: String
    public let reason: String
    /// `reason` as the system log may carry it: without text taken from the frame.
    public let logReason: String

    public init(frameID: String, reason: String, logReason: String? = nil) {
        self.frameID = frameID
        self.reason = reason
        self.logReason = logReason ?? reason
    }

    /// Event names the agents define. The log names these; any other value is outside text.
    private static let builtInEventNames: Set<String> = [
        "ConfigChange", "CwdChanged", "Elicitation", "ElicitationResult", "FileChanged", "InstructionsLoaded",
        "Notification", "PermissionDenied", "PermissionRequest", "PostCompact", "PostToolUse", "PostToolUseFailure",
        "PreCompact", "PreToolUse", "SessionEnd", "SessionStart", "Setup", "Stop", "StopFailure", "SubagentStart",
        "SubagentStop", "TaskCompleted", "TeammateIdle", "UserPromptSubmit", "WorktreeCreate", "WorktreeRemove",
    ]

    public static func unknownEvent(frameID: String, name: String) -> HookAdapterRejection {
        HookAdapterRejection(
            frameID: frameID, reason: "unknown hook_event_name: \(name)",
            logReason: "unknown hook_event_name: \(builtInEventNames.contains(name) ? name : "other")")
    }
}
