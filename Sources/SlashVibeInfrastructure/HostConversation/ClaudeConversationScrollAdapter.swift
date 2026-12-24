import AppKit
import SlashVibeDomain
import SlashVibeDeviceProtocols

@MainActor
public final class ClaudeConversationScrollAdapter: HostConversationScrollPort {
    private var session: (cli: String, gui: String)?
    private var target: ConversationScrollTarget?
    private var observation: (any ConversationScrollWindowSubscription)?
    private var revision: UInt64 = 0
    nonisolated(unsafe) private var activationObserver: NSObjectProtocol?
    private let foregroundPID: () throws -> pid_t
    private let resolve: @Sendable (pid_t, String) async throws -> ConversationScrollTarget
    private let current: @Sendable (ConversationScrollTarget, String) async -> Bool
    private let isForeground: @MainActor (pid_t) -> Bool
    private let send: @MainActor (Int, CGPoint) throws -> Void
    private let trusted: @Sendable () -> Bool
    private let observe: @MainActor (ConversationScrollTarget, @escaping @MainActor () -> Void) async throws -> any ConversationScrollWindowSubscription

    public convenience init() {
        self.init(
            foregroundPID: { try ConversationScrollTarget.foregroundPID(bundleID: "com.anthropic.claudefordesktop") },
            resolve: { try await ConversationScrollTargetResolver.shared.resolveClaude(pid: $0, guiSessionID: $1) },
            current: { await ConversationScrollTargetResolver.shared.isCurrent($0, guiSessionID: $1) },
            isForeground: { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0 },
            send: ConversationScrollTarget.send,
            trusted: { AXIsProcessTrusted() },
            observe: { target, changed in
                try await ConversationScrollWindowObserver(target: target) { _ in changed() }
            }
        )
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetTarget() }
        }
    }

    init(foregroundPID: @escaping () throws -> pid_t,
         resolve: @escaping @Sendable (pid_t, String) async throws -> ConversationScrollTarget,
         current: @escaping @Sendable (ConversationScrollTarget, String) async -> Bool,
         isForeground: @escaping @MainActor (pid_t) -> Bool,
         send: @escaping @MainActor (Int, CGPoint) throws -> Void, trusted: @escaping @Sendable () -> Bool,
         observe: @escaping @MainActor (ConversationScrollTarget, @escaping @MainActor () -> Void) async throws -> any ConversationScrollWindowSubscription) {
        self.foregroundPID = foregroundPID
        self.resolve = resolve
        self.current = current
        self.isForeground = isForeground
        self.send = send
        self.trusted = trusted
        self.observe = observe
    }

    public func bind(cliSessionID: String, guiSessionID: String) {
        resetTarget()
        session = (cliSessionID, guiSessionID)
    }

    public func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
        resetTarget()
        guard case .application(.claudeDesktopSession(let id)) = anchor else { throw .unsupportedHost }
        guard trusted() else { throw .permissionMissing }
        guard let session, session.cli == id, !session.gui.isEmpty else { throw .targetUnavailable }
        let request = revision
        do {
            let pid = try foregroundPID()
            let target = try await resolve(pid, session.gui)
            guard target.pid == pid, valid(request, target) else { throw HostConversationScrollError.targetChanged }
            let next = try await observe(target) { [weak self] in
                guard let self, self.revision == request else { return }
                self.resetTarget()
            }
            guard valid(request, target) else {
                next.cancel()
                throw HostConversationScrollError.targetChanged
            }
            observation = next
            guard await current(target, session.gui), valid(request, target) else {
                throw HostConversationScrollError.targetChanged
            }
            self.target = target
        } catch {
            guard request == revision else { throw .targetChanged }
            resetTarget()
            throw .targetUnavailable
        }
    }

    public func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool = { true }) async throws(HostConversationScrollError) {
        guard pixels != 0 else { return }
        let request = revision
        guard let target, let session, valid(request, target),
              await current(target, session.gui), valid(request, target) else {
            if revision == request { resetTarget() }
            throw .targetChanged
        }
        guard stillCurrent() else { throw .targetChanged }
        do { try send(pixels, target.point) }
        catch { resetTarget(); throw .eventCreationFailed }
    }

    private func valid(_ request: UInt64, _ target: ConversationScrollTarget) -> Bool {
        request == revision && !Task.isCancelled && trusted() && isForeground(target.pid)
    }

    public func clearTarget() { resetTarget() }

    public func resetTarget() {
        revision &+= 1
        target = nil
        observation?.cancel()
        observation = nil
    }

    deinit {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    }
}
