import Darwin
import Foundation
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
import SlashVibeInfrastructure

/// HookTransport socket ownership regression: do not steal the bind when a live instance is on the path, and do not unlink the other party's path on exit.
///
/// If the test host process started the transport with an unconditional unlink + bind, it would push the running app's
/// listener into an anonymous inode, and provider frames would silently lose their connection with refused from then on (Codex and Claude would both go mute).
@Suite struct HookTransportSocketOwnershipTests {

    private let dir: URL

    init() throws {
        // sockaddr_un.sun_path is limited to 104 bytes: the directory name must be short, otherwise ensureListening
        // silently skips on the path-too-long guard (the test once failed falsely because of this).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ht-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dir = dir
    }

    /// Create a real listening socket on path and return the fd (the caller is responsible for close).
    private func makeListener(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        _ = unlink(path)
        _ = path.withCString { cString in
            strncpy(&address.sun_path.0, cString, capacity - 1)
        }
        let bindResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bindResult == 0)
        try #require(listen(fd, 8) == 0)
        return fd
    }

    private func canConnect(to path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        _ = path.withCString { cString in
            strncpy(&address.sun_path.0, cString, capacity - 1)
        }
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }

    @Test
    func liveOwnerKeepsSocketWhenSecondTransportStarts() async throws {
        let path = dir.appendingPathComponent("owned.sock").path
        let ownerFD = try makeListener(at: path)

        let second = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        await second.activate()
        // Give the ensureListening detached task a moment to make the "has peer → skip" decision
        try await Task.sleep(for: .milliseconds(300))
        await second.shutdown()

        // Key assertion: the path was not stolen (the file is still there, still connects to the original listener), and second.shutdown() also did not unlink it
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(canConnect(to: path))
        close(ownerFD)
    }

    @Test
    func staleSocketFileIsTakenOverAndCleanedOnStop() async throws {
        let path = dir.appendingPathComponent("stale.sock").path
        // Dead file: no listener at all
        FileManager.default.createFile(atPath: path, contents: nil)

        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        await transport.activate()
        defer { Task { await transport.shutdown() } }
        // A connection is the only proof of the bind: the stale file connects to nothing until it is taken over.
        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections on the stale path")

        await transport.shutdown()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test
    func deactivateKeepsFrameStreamUsableAfterRestart() async throws {
        let path = dir.appendingPathComponent("restart.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        try sendEnvelope(to: path, promptID: "first")
        let first = try #require(await nextFrame(from: frames))
        #expect(first.1.context.cwd == "/tmp/first")

        await transport.deactivate()
        #expect(!FileManager.default.fileExists(atPath: path))

        await transport.activate()
        try await UnixSocketProbe.waitUntilTakingConnections(
            atPath: path, "the transport takes connections again after a re-activate")
        try sendEnvelope(to: path, promptID: "second")
        let second = try #require(await nextFrame(from: frames))
        #expect(second.1.context.cwd == "/tmp/second")
    }

    @Test
    func suspendClosesIdleConnectionWithoutWaitingForPeer() async throws {
        let path = dir.appendingPathComponent("idle.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        await transport.activate()
        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let peerFD = try openConnection(to: path)
        defer { close(peerFD) }

        // The peer sends no bytes; suspend must still reclaim the reader without depending on the peer disconnecting first.
        await transport.deactivate()
        #expect(!FileManager.default.fileExists(atPath: path))
        await transport.shutdown()
    }

    @Test
    func closingAConnectionDoesNotLetItsReaderTakeTheNextConnectionsFrames() async throws {
        let path = dir.appendingPathComponent("handoff.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }
        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")

        let firstPeer = try openConnection(to: path)
        defer { close(firstPeer) }
        try sendEnvelopes(on: firstPeer, "first")
        let first = try #require(await nextFrame(from: frames))
        #expect(first.1.context.cwd == "/tmp/first")

        // Releasing a connection (the write-back lane does this) must hand the fd over cleanly: the next connection's
        // frames belong to the next connection, never to the reader that was just released.
        await transport.closeConnection(first.0)

        let secondPeer = try openConnection(to: path)
        defer { close(secondPeer) }
        try sendEnvelopes(on: secondPeer, "second")
        let second = try #require(await nextFrame(from: frames))
        #expect(second.0 != first.0)
        #expect(second.1.context.cwd == "/tmp/second")
    }

    @Test
    func aSplitEnvelopeAndItsNeighboursArriveInOrderOnOneConnection() async throws {
        let path = dir.appendingPathComponent("burst.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let fd = try openConnection(to: path)
        defer { close(fd) }
        let middle = String(repeating: "m", count: 2_500)
        try sendEnvelopes(on: fd, "first", middle, "last")
        let first = try #require(await nextFrame(from: frames))
        let second = try #require(await nextFrame(from: frames))
        let last = try #require(await nextFrame(from: frames))
        #expect(first.1.context.cwd == "/tmp/first")
        #expect(second.1.context.cwd == "/tmp/\(middle)")
        #expect(last.1.context.cwd == "/tmp/last")
    }

    @Test
    func aBlockingConnectionThatGoesQuietGetsItsReplyAndItsNextFrameIsRead() async throws {
        let path = dir.appendingPathComponent("quiet.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let fd = try openConnection(to: path)
        defer { close(fd) }
        try sendEnvelopes(on: fd, "ask", deliveryMode: .blocking)
        let asked = try #require(await nextFrame(from: frames))
        let reply = Data("{\"decision\":\"allow\"}".utf8)
        try #require(await transport.sendResponse(reply, on: asked.0))
        #expect(readExactly(reply.count + 1, from: fd) == reply + Data([0x0A]))

        try sendEnvelopes(on: fd, "later")
        let later = try #require(await nextFrame(from: frames))
        #expect(later.0 == asked.0)
        #expect(later.1.context.cwd == "/tmp/later")
    }

    @Test(.bug(id: "large-hook-frame-dropped", "A large hook can run out of send time while the app waits between reads"))
    func aConnectionThatPausesBetweenMessagesHasEachOneReadWithoutDelay() async throws {
        let path = dir.appendingPathComponent("paced.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let fd = try openConnection(to: path)
        defer { close(fd) }
        // Each message waits for the previous frame, so the reader nearly always has to wake from an empty socket,
        // however fast this build parses. A large message does not guarantee that: a slow reader never drains it.
        // A reader that looks again only after 25 ms needs at least 10 s for 400 rounds; one woken by the socket needs
        // well under 1 ms a round. The 8 s limit allows a loaded machine 20 ms a round. The exchange runs at the
        // reader's priority so that parallel suites do not count against the reader.
        let elapsed = try await Task(priority: .userInitiated) {
            try await ContinuousClock().measure {
                for round in 0..<400 {
                    try sendEnvelopes(on: fd, "round-\(round)")
                    let frame = try #require(await nextFrame(from: frames))
                    try #require(frame.1.context.cwd == "/tmp/round-\(round)")
                }
            }
        }.value
        #expect(elapsed < .seconds(8))
    }

    @Test
    func deactivatingMidFrameReportsTheDisconnectWithoutWaitingForPeer() async throws {
        let path = dir.appendingPathComponent("partial.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let events = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let peerFD = try openConnection(to: path)
        defer { close(peerFD) }
        try sendEnvelopes(on: peerFD, "whole")
        // No newline, and far more than the socket buffers: the send returns only once the reader is inside the frame.
        try send(Data("{\"payload\":\"".utf8) + Data(repeating: 0x78, count: 64 * 1024), on: peerFD)

        await transport.deactivate()
        await transport.shutdown()

        var peerID: HookTransportConnectionID?
        var seen: [String] = []
        for await event in events {
            switch event {
            case .frame(let id, let frame):
                peerID = id
                seen.append("frame \(frame.context.cwd ?? "")")
            case .disconnected(let id) where id == peerID:
                seen.append("disconnected")
            case .disconnected:
                // The readiness probe's own connection.
                break
            }
        }
        #expect(seen == ["frame /tmp/whole", "disconnected"])
    }

    @Test
    func sendResponseWritesLargeFrameCompletely() async throws {
        let path = dir.appendingPathComponent("write.sock").path
        let transport = HookTransport(sockets: [.codex: URL(fileURLWithPath: path)])
        let frames = await transport.events
        await transport.activate()
        defer { Task { await transport.shutdown() } }

        try await UnixSocketProbe.waitUntilTakingConnections(atPath: path, "the transport takes connections")
        let peerFD = try openConnection(to: path)
        defer { close(peerFD) }
        try sendEnvelopes(on: peerFD, "write")
        let frame = try #require(await nextFrame(from: frames))

        let payload = Data(repeating: 0x41, count: 512 * 1024)
        let expected = payload + Data([0x0A])
        let reader = Task { readExactly(expected.count, from: peerFD) }
        #expect(await transport.sendResponse(payload, on: frame.0))
        #expect(await reader.value == expected)
    }

    private func sendEnvelope(to path: String, promptID: String) throws {
        let fd = try openConnection(to: path)
        defer { close(fd) }
        try sendEnvelopes(on: fd, promptID)
    }

    private func sendEnvelopes(on fd: Int32, _ promptIDs: String..., deliveryMode: DeliveryMode = .fireAndForget) throws {
        let envelopes = promptIDs.map { promptID in
            "{\"payload\":{\"prompt_id\":\"\(promptID)\"},\"context\":{\"captured_at\":\"2026-01-01T00:00:00Z\",\"cwd\":\"/tmp/\(promptID)\"},\"deliveryMode\":\"\(deliveryMode.rawValue)\"}\n"
        }.joined()
        try send(Data(envelopes.utf8), on: fd)
    }

    private func send(_ data: Data, on fd: Int32) throws {
        let sent = data.withUnsafeBytes { buffer in
            write(fd, buffer.baseAddress!, buffer.count)
        }
        try #require(sent == data.count)
    }

    private func readExactly(_ count: Int, from fd: Int32) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while result.count < count {
            let readCount = read(fd, &buffer, min(buffer.count, count - result.count))
            guard readCount > 0 else { break }
            result.append(contentsOf: buffer.prefix(readCount))
        }
        return result
    }

    private func openConnection(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        _ = path.withCString { cString in
            strncpy(&address.sun_path.0, cString, MemoryLayout.size(ofValue: address.sun_path) - 1)
        }
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        return fd
    }

    private func nextFrame(
        from stream: AsyncStream<HookTransportEvent>
    ) async -> (HookTransportConnectionID, HookIngestFrame)? {
        await withTaskGroup(of: (HookTransportConnectionID, HookIngestFrame)?.self) { group in
            group.addTask { for await case .frame(let id, let frame) in stream { return (id, frame) }; return nil }
            group.addTask { try? await Task.sleep(for: .seconds(2)); return nil }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }
}
