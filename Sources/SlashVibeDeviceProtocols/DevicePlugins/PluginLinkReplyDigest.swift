import Foundation

/// Wire payloads of the reply digest ops (plugin-link-v1 "Reply digest").

/// Plugin → host: the plugin can digest now; each one received makes the host start over (clearing the "settings need changing" stop).
public struct PluginLinkReplyDigestReady: Equatable, Sendable, Codable {
    public init() {}
}

/// Plugin → host: the plugin can no longer digest (currently `notConfigured`); the host only logs it.
public struct PluginLinkReplyDigestUnavailable: Equatable, Sendable, Codable {
    public let reason: String

    public init(reason: String) { self.reason = reason }
}

/// Host → plugin: digest one reply. `task` and `reply` are the original text; truncation is up to the plugin.
public struct PluginLinkReplyDigestRequest: Equatable, Sendable, Codable {
    public let id: String
    public let task: String
    public let reply: String
    /// App interface language: `en` / `zh-Hans`.
    public let language: String

    public init(id: String, task: String, reply: String, language: String) {
        self.id = id
        self.task = task
        self.reply = reply
        self.language = language
    }
}

/// Plugin → host: the digested short text (one to three lines, each starting with `- `).
public struct PluginLinkReplyDigestResult: Equatable, Sendable, Codable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

/// Plugin → host: digesting this request failed. `kind` is a closed set; any other value disconnects with invalidMessage;
/// `category` is only logged, and `message` is shown to the user as is.
public struct PluginLinkReplyDigestFailed: Equatable, Sendable, Codable {
    public enum Kind: String, Equatable, Sendable, Codable {
        /// Only a change to the plugin's settings will fix it: the host stops sending until the next `replyDigestReady`.
        case settings
        /// This reply keeps its original text and is retried later.
        case transient
    }

    public let id: String
    public let kind: Kind
    public let category: String
    public let message: String

    public init(id: String, kind: Kind, category: String, message: String) {
        self.id = id
        self.kind = kind
        self.category = category
        self.message = message
    }
}
