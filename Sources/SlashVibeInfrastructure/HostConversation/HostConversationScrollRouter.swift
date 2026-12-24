import SlashVibeDomain
import SlashVibeDeviceProtocols

@MainActor
public final class HostConversationScrollRouter: HostConversationScrollPort {
    private let codex: any HostConversationScrollPort
    private let claude: any HostConversationScrollPort
    private var selected: (any HostConversationScrollPort)?
    private var ready = false
    private var revision: UInt64 = 0

    public init(codex: any HostConversationScrollPort, claude: any HostConversationScrollPort) {
        self.codex = codex
        self.claude = claude
    }

    public func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
        let next: any HostConversationScrollPort
        switch anchor {
        case .application(.codexThread): next = codex
        case .application(.claudeDesktopSession): next = claude
        default:
            resetTarget()
            throw .unsupportedHost
        }
        if let selected, selected !== next { selected.resetTarget() }
        selected = next
        ready = false
        revision &+= 1
        let request = revision
        do {
            try await next.prepare(for: anchor)
        } catch {
            guard request == revision else { throw .targetChanged }
            next.resetTarget()
            throw error
        }
        guard request == revision else { throw .targetChanged }
        ready = true
    }

    public func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool = { true }) async throws(HostConversationScrollError) {
        guard ready, let selected else { throw .targetChanged }
        try await selected.scroll(pixels: pixels, stillCurrent: stillCurrent)
    }

    public func clearTarget() {
        revision &+= 1
        ready = false
        selected?.clearTarget()
    }

    public func resetTarget() {
        revision &+= 1
        ready = false
        codex.resetTarget()
        claude.resetTarget()
        selected = nil
    }
}
