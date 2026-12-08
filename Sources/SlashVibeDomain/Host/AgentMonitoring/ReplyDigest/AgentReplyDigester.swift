import Foundation

/// Rewrites an agent turn's final reply into short text for the device's small screen. The model call lives in a plugin (plugin-link-v1 "Reply digest");
/// this is only the digest plugin as the host sees it: whether there is one, whether it changed, and sending one request.
@MainActor
public protocol AgentReplyDigester: AnyObject {
    /// This start of the current digest plugin; nil = no digest plugin. Every ready from the digest plugin takes a new value.
    var generation: Int? { get }
    /// `generation` changed.
    var onGenerationChanged: (@MainActor () -> Void)? { get set }
    /// - Parameter task: the task the user gave in this turn, background only; may be empty.
    /// The returned text is not empty.
    func digest(_ reply: String, task: String) async throws(AgentReplyDigestError) -> String
}

public enum AgentReplyDigestError: Error, Equatable, Sendable {
    /// The plugin says only a change to its settings will fix it. `message` is the reason shown to the user.
    case needsSettings(category: String, message: String)
    /// The plugin says it cannot do it right now.
    case transient(category: String, message: String)
    /// The plugin did not answer in time.
    case noResponse
    /// The plugin answered with blank text.
    case emptyResult
    /// No digest plugin any more during the request.
    case unavailable

    /// Retrying with another reply will not help; the user needs to change the plugin's settings.
    public var needsSettingsChange: Bool {
        if case .needsSettings = self { return true }
        return false
    }

    /// Fixed category name for logs.
    public var category: String {
        switch self {
        case .needsSettings(let category, _), .transient(let category, _): category
        case .noResponse: "noResponse"
        case .emptyResult: "emptyResult"
        case .unavailable: "unavailable"
        }
    }
}
