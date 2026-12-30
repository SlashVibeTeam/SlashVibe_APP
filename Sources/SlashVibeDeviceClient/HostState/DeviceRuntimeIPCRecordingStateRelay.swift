import Foundation
import OSLog
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The Screen accepts a start with an increasing round and the matching stop (address 1, 0x2A).
/// The lock serializes capture, connection changes and writer ownership. No IPC or task cancellation
/// runs under the lock, so capture can enqueue both edges even while the previous write is waiting.
public final class DeviceRuntimeIPCRecordingStateRelay: DictationRecordingCuePort, @unchecked Sendable {
    private static let logger = Logger(subsystem: LogSubsystem.identifier, category: "recordingState")
    private let connectionStates: AsyncStream<ScreenConnectionState>
    private let send: @Sendable (USBRecordingState, EndpointBindingGeneration) async throws -> Void
    private let lock = NSLock()
    private var connectionTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var stopped = false
    private var lastRound: UInt32 = 0

    // The open round and the entire queue belong to one ready generation. Only lastRound survives a change.
    private var readyGeneration: EndpointBindingGeneration?
    private var openRound: UInt32?
    private var pending: [USBRecordingState] = []

    public init(
        connectionStates: AsyncStream<ScreenConnectionState>,
        send: @escaping @Sendable (USBRecordingState, EndpointBindingGeneration) async throws -> Void
    ) {
        self.connectionStates = connectionStates
        self.send = send
    }

    public func start() {
        lock.withLock {
            guard connectionTask == nil, !stopped else { return }
            connectionTask = Task { [weak self, connectionStates] in
                for await state in connectionStates {
                    guard !Task.isCancelled else { return }
                    self?.receiveConnection(state)
                }
                self?.receiveConnection(.disconnected)
            }
        }
    }

    public func stop() {
        let tasks = lock.withLock {
            stopped = true
            readyGeneration = nil
            openRound = nil
            pending.removeAll()
            let tasks = (connectionTask, sendTask)
            connectionTask = nil
            sendTask = nil
            return tasks
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
    }

    deinit { stop() }

    public func recordingStarted() {
        lock.withLock {
            guard readyGeneration != nil else { return }
            lastRound += 1
            openRound = lastRound
            pending.append(USBRecordingState(phase: .started, round: lastRound))
            scheduleSendLocked()
        }
    }

    public func recordingStopped() {
        lock.withLock {
            guard let round = openRound else { return }
            openRound = nil
            pending.append(USBRecordingState(phase: .stopped, round: round))
            scheduleSendLocked()
        }
    }

    private func receiveConnection(_ state: ScreenConnectionState) {
        let next = state.phase == .ready ? state.bindingGeneration : nil
        let obsolete = lock.withLock { () -> Task<Void, Never>? in
            guard !stopped, next != readyGeneration else { return nil }
            readyGeneration = next
            openRound = nil
            pending.removeAll()
            // Keep the writer slot occupied until even a cancellation-insensitive write returns.
            return sendTask
        }
        obsolete?.cancel()
    }

    private func scheduleSendLocked() {
        guard sendTask == nil, let generation = readyGeneration, !pending.isEmpty else { return }
        let state = pending.removeFirst()
        sendTask = Task { [weak self, send] in
            do {
                try Task.checkCancellation()
                try await send(state, generation)
            } catch is CancellationError where Task.isCancelled {
            } catch {
                Self.logger.notice(
                    "Recording state send failed phase=\(UInt(state.phase.rawValue), privacy: .public) round=\(UInt(state.round), privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
            self?.sendDidFinish()
        }
    }

    private func sendDidFinish() {
        lock.withLock {
            sendTask = nil
            scheduleSendLocked()
        }
    }
}
