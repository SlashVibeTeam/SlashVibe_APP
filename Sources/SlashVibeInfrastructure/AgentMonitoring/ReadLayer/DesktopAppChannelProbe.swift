import Foundation
import SlashVibeDomain

/// The desktop app channel of an agent whose running app shows every tracked session: Grok Bot's only channel, and the rule behind
/// the desktop channels of Codex and OpenCode (design/agents/grok-bot.md, codex.md and opencode.md, "Perception").
///
/// While the app runs, every session is held by its host process, `authoritative`; when it is closed, every session is absent. It is
/// written over the `AgentAppRunStateSource` port, so a test drives it with a source of its own.
public struct DesktopAppChannelProbe: ChannelProbe {

    private let appRunning: any AgentAppRunStateSource

    public init(appRunning: any AgentAppRunStateSource) {
        self.appRunning = appRunning
    }

    /// The channel's result for a host process: held while there is one, absent otherwise.
    public static func result(host: AgentHostProcess?) -> ProbeResult {
        guard let host else { return .absent(.authoritative) }
        return .held(
            AgentProcessIdentity(pid: host.pid, launchTime: host.launchTime, kind: .guiApp),
            reliability: .authoritative)
    }

    public func probe(_ targets: [LivenessProbeTarget], forceRefresh: Bool = false) async -> [SessionProbeResult] {
        let host = await appRunning.runningHostProcess()
        let result = Self.result(host: host)
        return targets.map { SessionProbeResult(sessionID: $0.sessionID, channels: [result]) }
    }
}
