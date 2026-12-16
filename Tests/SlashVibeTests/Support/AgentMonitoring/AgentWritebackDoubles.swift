import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeApplication

/// Empty hook transport: frames/connectionLost end immediately, sendResponse always succeeds.
final class HookTransportSpy: HookFrameSource, @unchecked Sendable {
    let frames: AsyncStream<(HookTransportConnectionID, HookIngestFrame)> =
        AsyncStream { $0.finish() }
    let connectionLost: AsyncStream<HookTransportConnectionID> =
        AsyncStream { $0.finish() }

    func sendResponse(_ data: Data, on connectionID: HookTransportConnectionID) async -> Bool {
        true
    }

    func closeConnection(_ connectionID: HookTransportConnectionID) async {}
}

/// No-op double for the completion / jump ports (fills coordinator constructor parameters).
final class CompletionJumpPortSpy: CompletionNotifier, JumpAnchorExecutionPort, @unchecked Sendable {
    func upsert(presence: AgentPresence) async {}
    func remove(turnID: TurnID) async {}
    func open(_ anchor: JumpAnchor) async throws(JumpAnchorExecutionError) {}
}


actor CodexDaemonReplyPortSpy: CodexDaemonReplyPort {
    struct Steer: Equatable {
        let threadID: String
        let turnID: String
        let messageText: String
    }

    private(set) var steered: [Steer] = []

    func steer(threadID: String, turnID: String, messageText: String) async throws(CodexIPCReplyError) {
        steered.append(Steer(threadID: threadID, turnID: turnID, messageText: messageText))
    }
}
