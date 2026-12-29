import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The current gesture already identifies its host. Selecting a port must not
/// create a second notion of which handoff is ready.
public struct HostConversationScrollRouter: Sendable {
    let codex: any HostConversationScrollPort
    let claude: any HostConversationScrollPort

    public init(codex: any HostConversationScrollPort, claude: any HostConversationScrollPort) {
        self.codex = codex
        self.claude = claude
    }

    func port(for anchor: JumpAnchor) -> (any HostConversationScrollPort)? {
        switch anchor {
        case .application(.codexThread): codex
        case .application(.claudeDesktopSession): claude
        default: nil
        }
    }
}
