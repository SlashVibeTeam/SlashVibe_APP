import Foundation
import SlashVibeDeviceProtocols
import SlashVibeApplication
import SlashVibeDomain

/// Shared doubles for hook lane yield tests.
///
/// In contrast to `HookTransportSpy` (empty stream): frames are delivered actively by the test (simulating a relay connecting and sending frames),
/// `closeConnection` (yield = close the connection without writing a response) and `sendResponse` (normal writeback) are observable.

/// Hook transport that can send frames.
actor HookTransportProbe: HookFrameSource {
    nonisolated let events: AsyncStream<HookTransportEvent>
    private let continuation: AsyncStream<HookTransportEvent>.Continuation
    private var closedConnections: [HookTransportConnectionID] = []
    private var writtenResponses: [Data] = []
    private var holdsResponses = false
    private var responseContinuation: CheckedContinuation<Void, Never>?

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    nonisolated func disconnect(_ id: HookTransportConnectionID) {
        continuation.yield(.disconnected(id))
    }

    /// Simulates hook frames arriving after one relay connection.
    nonisolated func emit(_ frame: HookIngestFrame, on connectionID: HookTransportConnectionID) {
        continuation.yield(.frame(connectionID, frame))
    }

    /// Connections closed by the app side (yield / drain wrap-up), in order of occurrence.
    var closed: [HookTransportConnectionID] {
        closedConnections
    }

    /// Response bytes written out via `sendResponse` (normal approval writeback path).
    var responses: [Data] {
        writtenResponses
    }

    func sendResponse(_ data: Data, on connectionID: HookTransportConnectionID) async -> Bool {
        writtenResponses.append(data)
        if holdsResponses {
            await withCheckedContinuation { responseContinuation = $0 }
        }
        return true
    }

    func holdResponses() { holdsResponses = true }

    func releaseResponse() {
        holdsResponses = false
        responseContinuation?.resume()
        responseContinuation = nil
    }

    private var shouldHoldNextClose = false
    private(set) var heldClose: HookTransportConnectionID?
    private var closeContinuation: CheckedContinuation<Void, Never>?

    func holdNextClose() { shouldHoldNextClose = true }

    func resumeHeldClose() {
        shouldHoldNextClose = false
        heldClose = nil
        closeContinuation?.resume()
        closeContinuation = nil
    }

    func closeConnection(_ connectionID: HookTransportConnectionID) async {
        closedConnections.append(connectionID)
        guard shouldHoldNextClose else { return }
        shouldHoldNextClose = false
        heldClose = connectionID
        await withCheckedContinuation { closeContinuation = $0 }
    }
}

/// Collection box for hook lane yield events (a test observation point across actor boundaries).
final class HookLaneYieldEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [HookLaneYieldEvent] = []

    var all: [HookLaneYieldEvent] {
        lock.lock(); defer { lock.unlock() }
        return events
    }

    func append(_ event: HookLaneYieldEvent) {
        lock.lock(); defer { lock.unlock() }
        events.append(event)
    }
}
