import Foundation
import Testing
import SlashVibeDeviceProtocols
@testable import SlashVibeDeviceRuntimeCore

/// How a restart request ends, seen by its caller, when the write does not complete.
@Suite(.serialized)
struct CDCRestartWriteTests {
    enum Ending: CaseIterable, Sendable {
        case connectionReplaced, portClosed, writeFailed, writeTimedOut, callerGaveUp
    }

    @Test(.bug(id: "unsent-restart-spends-budget",
               "a restart of which no byte left the Mac was counted as one of the Screen's restart attempts"),
          arguments: Ending.allCases)
    func aRestartThatWroteNoByteIsNotSent(_ ending: Ending) async throws {
        let port = ScriptedSerialPort(accepting: 0, failingWith: ending == .writeFailed ? EIO : nil)

        let failure = try await restartFailure(over: port, ending: ending)

        #expect(failure as? ScreenFirmwareDeviceRestartError == .notSent)
        #expect(port.acceptedByteCount == 0)
    }

    @Test(arguments: Ending.allCases)
    func aRestartThatGotBytesOutIsNotCalledUnsent(_ ending: Ending) async throws {
        let port = ScriptedSerialPort(accepting: 3, failingWith: ending == .writeFailed ? EIO : nil)

        let failure = try await restartFailure(over: port, ending: ending)

        #expect(failure != nil)
        #expect(failure as? ScreenFirmwareDeviceRestartError != .notSent)
        #expect(port.acceptedByteCount == 3)
    }

    @Test(.bug(id: "unsent-restart-spends-budget",
               "a restart given up while another write held the port was counted as an attempt"))
    func aRestartGivenUpBeforeItsTurnIsNotSent() async throws {
        let port = ScriptedSerialPort(accepting: 0, failingWith: nil)
        let connection = SerialRestartConnection(port: port, writeTimeout: .seconds(8))
        let (transport, generation) = try await readyTransport(connection)
        defer { Task { await transport.stop() } }
        connection.device.suspendNextWrite()
        let holder = Task { try await transport.sendInputCommand(.rotateNext) }
        try await connection.device.waitUntilWriteIsSuspended()

        let restart = Task { try await transport.restartCurrentDevice(expectedGeneration: generation) }
        restart.cancel()

        await #expect(throws: ScreenFirmwareDeviceRestartError.notSent) { try await restart.value }
        #expect(port.writeCount == 0)
        await connection.device.resumeSuspendedWrite()
        _ = try? await holder.value
    }

    private func restartFailure(over port: ScriptedSerialPort, ending: Ending) async throws -> (any Error)? {
        let connection = SerialRestartConnection(
            port: port, writeTimeout: ending == .writeTimedOut ? .milliseconds(100) : .seconds(8))
        let (transport, generation) = try await readyTransport(connection)
        defer { Task { await transport.stop() } }
        let restart = Task { try await transport.restartCurrentDevice(expectedGeneration: generation) }
        switch ending {
        case .connectionReplaced, .portClosed, .callerGaveUp:
            // The frame is waiting for room in the output queue when its ending arrives.
            try await screenLinkEventually { port.isRefusing }
            if ending == .connectionReplaced { connection.device.finish() }
            if ending == .portClosed { await connection.serial.close() }
            if ending == .callerGaveUp { restart.cancel() }
        case .writeFailed, .writeTimedOut:
            break
        }
        do {
            try await restart.value
            return nil
        } catch {
            return error
        }
    }

    private func readyTransport(
        _ connection: SerialRestartConnection
    ) async throws -> (CDCTransport, EndpointBindingGeneration) {
        let factory = CDCConnectionFactory([connection, CDCConnectionDouble()])
        let transport = CDCTransport(
            firmwareInspectionTimeout: .milliseconds(200),
            discoverPaths: { ["/dev/cu.test0"] },
            makeConnection: { _ in factory.next() })
        let states = CDCStateRecorder(stream: transport.connectionStates)
        await transport.start()
        try await screenLinkEventually { states.contains(phase: .ready) }
        let generation = try #require(states.latest { $0.phase == .ready }?.bindingGeneration)
        return (transport, generation)
    }
}

/// Takes `accepting` bytes, then either fails with `failingWith` or reports a full output queue for ever.
private final class ScriptedSerialPort: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let errorCode: Int32?
    private var accepted = 0
    private var writes = 0
    private var refusals = 0

    init(accepting limit: Int, failingWith errorCode: Int32?) {
        self.limit = limit
        self.errorCode = errorCode
    }

    var acceptedByteCount: Int { lock.withLock { accepted } }
    var writeCount: Int { lock.withLock { writes } }
    var isRefusing: Bool { lock.withLock { refusals > 0 } }

    var systemCalls: POSIXCDCSystemCalls {
        var calls = POSIXCDCSystemCalls(
            open: { _ in (40, nil) },
            setExclusive: { _ in nil },
            configureRawMode: { _ in nil },
            setDTRAndRTS: { _ in nil },
            flushInput: { _ in },
            close: { _ in })
        calls.write = { [self] _, buffer in
            lock.withLock {
                writes += 1
                let count = min(limit - accepted, buffer.count)
                if count > 0 {
                    accepted += count
                    return (count, 0)
                }
                refusals += 1
                return (-1, errorCode ?? EAGAIN)
            }
        }
        return calls
    }
}

/// The double answers the handshake; only the restart frame goes through a real `POSIXCDCConnection`.
private final class SerialRestartConnection: CDCCallbackWriter, CDCWriteTelemetry, @unchecked Sendable {
    private static let restartFrame = USBHDLCFrameCodec.encode(USBHDLCFrame(
        address: .debug, body: Data(CDCDebugTextMapper.firmwareRestartCommand.utf8)))

    let device = CDCConnectionDouble()
    let serial: POSIXCDCConnection

    init(port: ScriptedSerialPort, writeTimeout: Duration) {
        serial = POSIXCDCConnection(
            path: "/dev/cu.restart-\(UUID().uuidString)", systemCalls: port.systemCalls,
            startsReadLoop: false, writeTimeout: writeTimeout)
    }

    var bytes: AsyncStream<Data> { device.bytes }

    func open() async throws {
        try await serial.open()
        try await device.open()
    }

    func close() async {
        await serial.close()
        await device.close()
    }

    func write(_ data: Data) async throws {
        try await device.write(data)
    }

    func enqueueWrite(
        _ data: Data, validation: @escaping @Sendable () -> Bool,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) -> CDCWriteCancellation {
        guard data != Self.restartFrame else {
            return serial.enqueueWrite(data, validation: validation, completion: completion)
        }
        Task { [device] in
            do {
                try await device.write(data)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
        return CDCWriteCancellation()
    }

    func takeLastWriteMetrics() -> CDCWriteMetrics? {
        serial.takeLastWriteMetrics()
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
