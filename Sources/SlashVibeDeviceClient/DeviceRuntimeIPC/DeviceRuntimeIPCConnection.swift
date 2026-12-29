import Darwin
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Host-side IPC connection: blocking connect, hello/helloAck handshake, request-response correlated by id,
/// events channel fanned out per stream, reverse requests (cli.*) dispatched to the host handler.
/// Session disconnect: in-flight requests fail with connClosed, the capability snapshot is cleared, connectionStates re-emits
/// disconnected, and the streams stay alive waiting for reconnect (attach a new socket path + re-handshake);
/// only an explicit shutdown terminates all streams.
actor DeviceRuntimeIPCConnection {
    static let helloOp = "hello"

    /// Session event outlet: the assembly root connects `SlashVibeLog` (devicePlugin category, the same
    /// logger category as the helper side), so both ends of a disconnect land in the same filter. Silent when not injected.
    /// Evidence lines take notice and above: notice is the os_log default level and is persisted; info goes only to the in-memory ring
    /// buffer and cannot be found afterwards with `log show`.
    private let log: @Sendable (String, LogLevel) -> Void
    /// Slow-write threshold: a normal write takes sub-millisecond; exceeding this means the peer's read side or the kernel buffer is applying pressure.
    private static let slowWriteMilliseconds: UInt64 = 100

    let connectionStates = DeviceRuntimeIPCStreamFanout<ScreenConnectionState>(retainsLatest: true)
    let capabilities = DeviceRuntimeIPCStreamFanout<DeviceRuntimeIPCCapabilities>(retainsLatest: true)
    let inboundEvents = DeviceRuntimeIPCStreamFanout<ScreenInboundObservation>()
    let settingsResponses = DeviceRuntimeIPCStreamFanout<ScreenSettingsResponse>()
    let firmwareSessionEvents = DeviceRuntimeIPCStreamFanout<DeviceRuntimeIPCFirmwareSessionEventCarrier>()
    let projectionResults = DeviceRuntimeIPCStreamFanout<DisplaySnapshotResult>()
    let inputDiagnostics = DeviceRuntimeIPCStreamFanout<ScreenDebugInputDiagnosticsObservation>()
    let pluginInputEvents = DeviceRuntimeIPCStreamFanout<DevicePluginDisplayInputEvent>()
    let displayChannelStates = DeviceRuntimeIPCStreamFanout<DisplayChannel>(retainsLatest: true)
    let capabilityBox = DeviceRuntimeIPCCapabilityBox()

    typealias ReverseHandler = @Sendable (Data?) async throws -> Data?
    private var reverseHandlers: [String: ReverseHandler] = [:]

    /// Shutdown wakes a blocked reader or writer. Keep the descriptor reserved until
    /// every queued use releases this socket, so a new helper cannot inherit old writes.
    private final class Session: Sendable {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    private struct Pending {
        let reply: CheckedContinuation<DeviceRuntimeIPCResponse, Error>
        let timer: Task<Void, Never>
        let write: DispatchWorkItem
    }

    private var session: Session?
    var maintenance: Maintenance?
    private var lastBinding: EndpointBindingGeneration?
    private var pending: [UUID: Pending] = [:]
    private var readerTask: Task<Void, Never>?
    private var terminated = false
    /// The how-many-th attach within this process (incremented on each helper restart); session logs use it to distinguish before and after a restart.
    private var sessionIndex = 0
    private let writeProbe = DeviceRuntimeIPCWriteProbe()
    /// Only one frame is allowed to be written at a time on the same fd; requests and receipts share this serial queue: when two writes run concurrently,
    /// the bytes of one write land in the middle of another frame's payload, and the peer decodes a garbage length from the frame header and disconnects.
    /// The single-writer semantics of the write side match the helper's `DeviceRuntimeIPCSender`.
    private let writeQueue = DispatchQueue(
        label: "ai.slashvibe.desktop.deviceRuntime.ipcWrite", qos: .userInitiated)

    init(log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }) {
        self.log = log
    }

    /// Establish a session (shared by first connect and reconnect): start the read loop immediately after connect.
    func attach(socketPath: String) throws {
        guard session == nil, !terminated else {
            throw DeviceRuntimeIPCConnectionError.connClosed
        }
        let socket = Session(fd: try Self.connectFD(socketPath: socketPath))
        session = socket
        sessionIndex += 1
        readerTask = Task.detached(priority: .userInitiated) { [self] in
            await readLoop(socket)
        }
    }

    func shutdown() async {
        guard !terminated else { return }
        terminated = true
        // Mark inactive first, then close the fd: if the read loop is woken by the fd closing, it must not go through failSession and leave a
        // disconnect log shaped like a crash.
        let wasActive = session != nil
        failPendingAndClose()
        if wasActive {
            log("ipc.session end side=host session=#\(sessionIndex) cause=shutdown", .info)
        }
        connectionStates.finish()
        capabilities.finish()
        inboundEvents.finish()
        settingsResponses.finish()
        firmwareSessionEvents.finish()
        projectionResults.finish()
        inputDiagnostics.finish()
        pluginInputEvents.finish()
        displayChannelStates.finish()
    }

    // MARK: - Requests

    /// Register before writing. A caller can stop waiting even when a maintenance
    /// acquisition still needs the eventual reply to return ownership.
    func request(_ op: String, args: Data?, timeout: TimeInterval, id: UUID = UUID()) async throws -> Data? {
        guard let socket = session else { throw DeviceRuntimeIPCConnectionError.connClosed }
        let payload = try JSONEncoder().encode(DeviceRuntimeIPCRequest(id: id, op: op, args: args))
        let frame = DeviceRuntimeIPCFrame(channel: .control, kind: .message, payload: payload).encoded
        let response: DeviceRuntimeIPCResponse = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    resolve(id, .failure(DeviceRuntimeIPCConnectionError.timeout))
                }
                let write = makeWrite(frame, socket: socket, label: "request")
                pending[id] = Pending(reply: continuation, timer: timer, write: write)
                writeQueue.async(execute: write)
            }
        } onCancel: {
            Task { await self.resolve(id, .failure(CancellationError())) }
        }
        guard session === socket else { throw DeviceRuntimeIPCConnectionError.connClosed }
        guard response.ok else {
            throw DeviceRuntimeIPCConnectionError(response.error ?? DeviceRuntimeIPCError(code: .connClosed))
        }
        return response.result
    }

    private func resolve(_ id: UUID, _ result: Result<DeviceRuntimeIPCResponse, Error>) {
        guard let operation = pending.removeValue(forKey: id) else {
            if case .success(let response) = result { reclaimLateGrant(response) }
            return
        }
        operation.timer.cancel()
        operation.write.cancel()
        if case .failure = result, case .acquiring(id, let timeout) = maintenance, let socket = session {
            let expiry = Task {
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                guard case .abandoned(id, _, _) = maintenance else { return }
                failSession(socket, cause: "maintenance grant unknown after cancellation or timeout", level: .error)
            }
            maintenance = .abandoned(id, timeout, expiry)
        }
        operation.reply.resume(with: result)
    }

    func maintenanceConnection() throws -> Int {
        guard session != nil else { throw DeviceRuntimeIPCConnectionError.connClosed }
        return sessionIndex
    }

    func maintenanceUnconfirmed(_ cause: String) {
        if let session { failSession(session, cause: cause, level: .error) }
    }

    func handshake(client: String, timeout: TimeInterval) async throws -> DeviceRuntimeIPCCapabilities {
        guard let socket = session else { throw DeviceRuntimeIPCConnectionError.connClosed }
        let hello = DeviceRuntimeIPCHello(client: client)
        let args = try JSONEncoder().encode(hello)
        do {
            let result = try await request(Self.helloOp, args: args, timeout: timeout)
            guard session === socket, let result,
                  let ack = try? JSONDecoder().decode(DeviceRuntimeIPCHelloAck.self, from: result) else {
                throw DeviceRuntimeIPCConnectionError.connClosed
            }
            capabilityBox.store(ack.capabilities)
            log("ipc.session start side=host session=#\(sessionIndex)", .notice)
            return ack.capabilities
        } catch {
            log(
                "ipc.handshake failed side=host session=#\(sessionIndex) reason=\(error)",
                .error)
            throw error
        }
    }

    // MARK: - Reverse requests (helper → host, CLI control surface forwarding)

    func setReverseHandler(op: String, handler: @escaping ReverseHandler) {
        reverseHandlers[op] = handler
    }

    private func dispatchReverse(_ request: DeviceRuntimeIPCRequest, socket: Session) async {
        guard session === socket else { return }
        guard let handler = reverseHandlers[request.op] else {
            writeControlFrame(DeviceRuntimeIPCResponse.failure(
                id: request.id,
                error: DeviceRuntimeIPCError(code: .unknownOp, detail: request.op)))
            return
        }
        let response: DeviceRuntimeIPCResponse
        do {
            let result = try await handler(request.args)
            response = .success(id: request.id, result: result)
        } catch let error as DeviceRuntimeIPCError {
            response = .failure(id: request.id, error: error)
        } catch {
            response = .failure(
                id: request.id,
                error: DeviceRuntimeIPCError(code: .notReady, detail: String(describing: error)))
        }
        guard session === socket else { return }
        writeControlFrame(response)
    }

    private func writeControlFrame(_ response: DeviceRuntimeIPCResponse) {
        guard let socket = session else { return }
        do {
            let payload = try JSONEncoder().encode(response)
            let frame = DeviceRuntimeIPCFrame(channel: .control, kind: .message, payload: payload).encoded
            writeQueue.async(execute: makeWrite(frame, socket: socket, label: "controlResponse"))
        } catch {
            log("ipc.control response encoding failed", .error)
        }
    }

    private func makeWrite(_ frame: Data, socket: Session, label: String) -> DispatchWorkItem {
        DispatchWorkItem { @Sendable [self, writeProbe, log] in
            if !Self.writeFrame(frame, fd: socket.fd, probe: writeProbe, label: label, log: log) {
                // A partial frame leaves this byte stream unusable.
                Task { await self.failSession(socket, cause: "writeFailed label=\(label)", level: .error) }
            }
        }
    }

    // MARK: - Read loop and routing

    /// A blocking read must run on the global executor (nonisolated): if the actor executor is occupied by read,
    /// request registration (awaitResponse) and disconnect teardown would all queue up and deadlock. Hop back to the actor per frame for routing.
    private nonisolated func readLoop(_ socket: Session) async {
        var decoder = DeviceRuntimeIPCFrameDecoder()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let received = read(socket.fd, &buffer, buffer.count)
            if received > 0 {
                let frames: [DeviceRuntimeIPCFrame]
                do {
                    frames = try decoder.append(Data(buffer[0..<received]))
                } catch {
                    await failSession(socket,
                        cause: "frameDecode raw=\(String(describing: error)) chunk_bytes=\(received)",
                        level: .error)
                    return
                }
                for frame in frames {
                    let alive = await route(frame, socket: socket)
                    if !alive { return }
                }
                continue
            }
            if received == 0 {
                await failSession(socket, cause: "peerClosed", level: .notice)
                return
            }
            let readError = errno
            if readError != EINTR {
                await failSession(socket, cause: "readFailed errno=\(readError)", level: .notice)
                return
            }
        }
    }

    /// Returning false means the session has ended and the read loop exits.
    private func route(_ frame: DeviceRuntimeIPCFrame, socket: Session) -> Bool {
        guard session === socket else { return false }
        switch frame.channel {
        case .control:
            guard frame.kind == .message else { return true }
            // The envelope is isomorphic in both directions (device-runtime-ipc-v1.md "control channel"): a request carries `op` and a response carries `ok`,
            // the two have mutually exclusive fields, so decode order creates no ambiguity.
            if let request = try? JSONDecoder().decode(DeviceRuntimeIPCRequest.self, from: frame.payload) {
                Task { await dispatchReverse(request, socket: socket) }
                return true
            }
            if let response = try? JSONDecoder().decode(DeviceRuntimeIPCResponse.self, from: frame.payload) {
                resolve(response.id, .success(response))
                return true
            }
            failSession(socket,
                cause: "controlFrameUndecodable bytes=\(frame.payload.count)", level: .error)
            return false
        case .events:
            guard frame.kind == .message,
                  let envelope = try? JSONDecoder().decode(DeviceRuntimeIPCEventEnvelope.self, from: frame.payload) else { return true }
            if let dropped = envelope.dropped, dropped > 0 {
                log(
                    "ipc.events dropped side=host session=#\(sessionIndex) stream=\(envelope.stream) count=\(dropped)",
                    .notice)
            }
            if let payload = envelope.payload {
                routeEventEnvelope(envelope.stream, payload: payload)
            }
            return true
        }
    }

    private func routeEventEnvelope(_ stream: String, payload: Data) {
        switch DeviceRuntimeIPCStream(rawValue: stream) {
        case .connectionStates:
            if let value = try? JSONDecoder().decode(ScreenConnectionState.self, from: payload) {
                if let binding = value.bindingGeneration { lastBinding = binding }
                connectionStates.yield(value)
            }
        case .capabilities:
            if let snapshot = try? JSONDecoder().decode(DeviceRuntimeIPCCapabilities.self, from: payload) {
                capabilityBox.store(snapshot)
                capabilities.yield(snapshot)
            }
        case .inboundEvents:
            if let value = try? JSONDecoder().decode(ScreenInboundObservation.self, from: payload) {
                inboundEvents.yield(value)
            }
        case .settingsResponses:
            if let value = try? JSONDecoder().decode(ScreenSettingsResponse.self, from: payload) {
                settingsResponses.yield(value)
            }
        case .firmwareSessionEvents:
            if let value = try? JSONDecoder().decode(DeviceRuntimeIPCFirmwareSessionEventCarrier.self, from: payload) {
                firmwareSessionEvents.yield(value)
            }
        case .projectionResults:
            if let value = try? JSONDecoder().decode(DisplaySnapshotResult.self, from: payload) {
                projectionResults.yield(value)
            }
        case .inputDiagnostics:
            if let value = try? JSONDecoder().decode(ScreenDebugInputDiagnosticsObservation.self, from: payload) {
                inputDiagnostics.yield(value)
            }
        case .pluginInputEvents:
            if let value = try? JSONDecoder().decode(DevicePluginDisplayInputEvent.self, from: payload) {
                pluginInputEvents.yield(value)
            }
        case .displayChannelStates:
            if let value = try? JSONDecoder().decode(DisplayChannel.self, from: payload) {
                displayChannelStates.yield(value)
            }
        case nil:
            // Unknown stream names are ignored for forward compatibility: a new stream does not break an old client.
            break
        }
    }

    /// Teardown on session disconnect (read EOF / decode failure / peer closed / write failure): the streams stay alive waiting for reconnect;
    /// re-emit disconnected so consumers take the existing disconnect path. cause and level go only into the log and play no part in judgment:
    /// protocol violations and write failures are error, and a peer disconnect is notice.
    private func failSession(_ socket: Session, cause: String, level: LogLevel) {
        guard session === socket else { return }
        let writeInflightMaximum = writeProbe.maximumInFlight
        log(
            "ipc.session end side=host session=#\(sessionIndex) cause=\(cause) write_inflight_max=\(writeInflightMaximum)",
            level)
        let disconnected = ScreenConnectionState(phase: .disconnected, bindingGeneration: lastBinding)
        failPendingAndClose()
        connectionStates.yield(disconnected)
    }

    private func failPendingAndClose() {
        if let session { Darwin.shutdown(session.fd, SHUT_RDWR) }
        session = nil
        if case .abandoned(_, _, let expiry) = maintenance { expiry.cancel() }
        maintenance = nil
        lastBinding = nil
        readerTask?.cancel()
        readerTask = nil
        capabilityBox.clear()
        for id in Array(pending.keys) {
            resolve(id, .failure(DeviceRuntimeIPCConnectionError.connClosed))
        }
    }

    private nonisolated static func connectFD(socketPath: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DeviceRuntimeIPCConnectionError.connectFailed(errno) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard !pathBytes.isEmpty,
              pathBytes.count <= MemoryLayout<sockaddr_un>.size - MemoryLayout<sa_family_t>.size - 1 else {
            Darwin.close(fd)
            throw DeviceRuntimeIPCConnectionError.connectFailed(ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw DeviceRuntimeIPCConnectionError.connectFailed(code)
        }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// A single write: record concurrency and elapsed time, then hand to `writeAll`. Serialization is in `writeQueue`; here only
    /// "a second write in flight on the same fd" and "this write's elapsed time" are carried into the unified log.
    private nonisolated static func writeFrame(
        _ data: Data,
        fd: Int32,
        probe: DeviceRuntimeIPCWriteProbe,
        label: String,
        log: @Sendable (String, LogLevel) -> Void
    ) -> Bool {
        let inflight = probe.begin()
        defer { probe.end() }
        if inflight > 1 {
            // Warning level: two writes sharing one fd corrupt the byte stream, and this should not appear when serialization is in place.
            log(
                "ipc.write overlap side=host inflight=\(inflight) label=\(label) bytes=\(data.count)",
                .warning)
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let failure = writeAll(fd, data)
        let elapsedMilliseconds = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        if let failure {
            log(
                "ipc.write failed side=host label=\(label) bytes=\(data.count) errno=\(failure) elapsed_ms=\(elapsedMilliseconds)",
                .error)
            return false
        }
        if elapsedMilliseconds >= Self.slowWriteMilliseconds {
            log(
                "ipc.write slow side=host label=\(label) bytes=\(data.count) elapsed_ms=\(elapsedMilliseconds)",
                .notice)
        }
        return true
    }

    /// Blocking write of the full buffer; returning nil means the write finished, and non-nil is the errno on failure
    /// (the connection has SO_SNDTIMEO configured, and a timeout lands as EAGAIN).
    private nonisolated static func writeAll(_ fd: Int32, _ data: Data) -> Int32? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < data.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR {
                    continue
                }
                return errno
            }
            return nil
        }
    }
}
