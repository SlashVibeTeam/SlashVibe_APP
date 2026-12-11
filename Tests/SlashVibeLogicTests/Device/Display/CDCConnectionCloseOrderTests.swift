import Darwin
import Foundation
import Testing
@testable import SlashVibeDeviceRuntimeCore

/// libdispatch: a read source's descriptor may be closed only from its cancel handler.
@Suite(.serialized)
struct CDCConnectionCloseOrderTests {
    @Test(.bug(
        id: "cdc-close-before-read-source-cancel",
        "closing the CDC descriptor before its read source was cancelled logged 'monitored resource vanished' on every helper stop"
    ))
    func descriptorClosesFromReadSourceCancelHandlerBeforeCloseReturns() async throws {
        let fixture = try PipeFixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        try await connection.open()

        await connection.close()

        #expect(fixture.closingQueueLabels == ["com.slashvibe.screen.link.read"])
    }

    /// The transport reopens the port as soon as the byte stream ends; the old descriptor must be gone by then.
    @Test
    func byteStreamEndsOnlyAfterDescriptorIsClosed() async throws {
        let fixture = try PipeFixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        try await connection.open()
        fixture.closeWriteEnd()

        for await _ in connection.bytes {}

        #expect(fixture.closingQueueLabels == ["com.slashvibe.screen.link.read"])
        await connection.close()
        #expect(fixture.closingQueueLabels.count == 1)
    }
}

private final class PipeFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cdc-close-order-\(UUID())")
    private let readEnd: Int32
    private var writeEnd: Int32
    private var labels: [String] = []

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        readEnd = descriptors[0]
        writeEnd = descriptors[1]
        _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)
    }

    var closingQueueLabels: [String] { lock.withLock { labels } }

    func connection() -> POSIXCDCConnection {
        let readEnd = readEnd
        let calls = POSIXCDCSystemCalls(
            open: { _ in (readEnd, nil) },
            setExclusive: { _ in nil },
            configureRawMode: { _ in nil },
            setDTRAndRTS: { _ in nil },
            flushInput: { _ in },
            close: { [self] descriptor in
                let label = String(cString: __dispatch_queue_get_label(nil))
                lock.withLock { labels.append(label) }
                Darwin.close(descriptor)
            }
        )
        return POSIXCDCConnection(
            path: "/dev/test-cdc-close-order",
            systemCalls: calls,
            startsReadLoop: true,
            ownershipLeaseDirectory: directory
        )
    }

    func closeWriteEnd() {
        lock.withLock {
            if writeEnd >= 0 { Darwin.close(writeEnd) }
            writeEnd = -1
        }
    }

    func cleanup() {
        closeWriteEnd()
        try? FileManager.default.removeItem(at: directory)
    }
}
