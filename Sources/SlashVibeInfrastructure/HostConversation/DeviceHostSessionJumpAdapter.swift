import AppKit
import Foundation
import SlashVibeDomain

/// The Screen's input ownership can only be handed over after the target session has finished navigating.
public struct DeviceHostSessionJumpAdapter: JumpAnchorExecutionPort {
    private let executor: JumpAnchorExecutor
    private let focusClaudeSession: @Sendable (String) async -> Bool
    private let bindClaudeSession: @Sendable (String, String) async -> Void

    public init(
        executor: JumpAnchorExecutor,
        bindClaudeSession: @escaping @Sendable (String, String) async -> Void
    ) {
        self.init(executor: executor,
                  focusClaudeSession: { await ClaudeDesktopSessionFocus.waitUntilReady(guiSessionID: $0) },
                  bindClaudeSession: bindClaudeSession)
    }

    init(
        executor: JumpAnchorExecutor,
        focusClaudeSession: @escaping @Sendable (String) async -> Bool,
        bindClaudeSession: @escaping @Sendable (String, String) async -> Void
    ) {
        self.executor = executor
        self.focusClaudeSession = focusClaudeSession
        self.bindClaudeSession = bindClaudeSession
    }

    @concurrent
    public func open(_ anchor: JumpAnchor) async throws(JumpAnchorExecutionError) {
        guard !Task.isCancelled else { throw .executionFailed }
        if case .application(.claudeDesktopSession(let sessionID)) = anchor {
            guard let guiSessionID = try await executor.openClaudeSession(sessionID) else { throw .targetNotFound }
            guard !Task.isCancelled, await focusClaudeSession(guiSessionID), !Task.isCancelled else {
                throw .executionFailed
            }
            await bindClaudeSession(sessionID, guiSessionID)
            guard !Task.isCancelled else { throw .executionFailed }
            return
        }
        guard case .application(.codexThread(let threadID)) = anchor else {
            try await executor.open(anchor)
            return
        }
        guard let url = URL(string: "codex://threads/\(threadID)"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { throw .hostUnavailable }
        guard !Task.isCancelled else { throw .executionFailed }
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: .init())
        } catch {
            throw .executionFailed
        }
    }
}
