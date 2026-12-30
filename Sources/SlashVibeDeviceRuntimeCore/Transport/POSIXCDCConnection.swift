import Darwin
import Foundation
import OSLog
import SlashVibeDeviceProtocols
import SlashVibeDomain

public final class POSIXCDCConnection: CDCConnection, CDCWriteTelemetry, CDCCallbackWriter, @unchecked Sendable {
    private static let logger = Logger(subsystem: LogSubsystem.identifier, category: "screenTransport")
    public let bytes: AsyncStream<Data>
    public var ownershipPath: String? { path }
    public var physicalUSBRegistryID: UInt64? { openedDevice?.physicalUSBRegistryID }
    public var deviceInstanceIdentity: DeviceInstanceIdentity? { openedDevice?.deviceInstanceIdentity }
    private var openedDevice: CDCPortCandidate? { lock.withLock { fileDescriptor >= 0 ? openedUSBDevice : nil } }

    private let path: String
    private let systemCalls: POSIXCDCSystemCalls
    private let resolveUSBDevice: @Sendable (String) -> CDCPortCandidate?
    private let startsReadLoop: Bool
    private let ownershipLeaseDirectory: URL
    private let byteContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var fileDescriptor: Int32 = -1
    private var openedUSBDevice: CDCPortCandidate?
    private var ownershipLease: POSIXCDCPortOwnershipLease?
    private var releasesOwnershipLease = true
    private let writeTimeout: Duration
    private var connectionGeneration: UInt64 = 0
    private var terminalError: POSIXCDCConnectionError?
    private var lastWriteMetrics: CDCWriteMetrics?

    // Dedicated serial I/O lanes: one serial queue each for read and write; byte I/O does not go through the cooperative pool.
    private let readQueue = DispatchQueue(label: "com.slashvibe.screen.link.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "com.slashvibe.screen.link.write", qos: .userInitiated)
    private var readSource: DispatchSourceRead?
    private var readPollTimer: DispatchSourceTimer?
    private var descriptorTeardown: CDCDescriptorTeardown?
    private var pendingWriteJobs: [CDCPendingWrite] = []
    private var activeWriteJob: CDCPendingWrite?

    public convenience init(path: String) {
        self.init(
            path: path,
            systemCalls: .live,
            startsReadLoop: true,
            ownershipLeaseDirectory: FileManager.default.temporaryDirectory,
            resolveUSBDevice: IOKitSerialPortEnumerator.candidate(forPath:)
        )
    }

    init(
        path: String,
        systemCalls: POSIXCDCSystemCalls,
        startsReadLoop: Bool,
        ownershipLeaseDirectory: URL = FileManager.default.temporaryDirectory,
        writeTimeout: Duration = .seconds(5),
        byteBufferCapacity: Int = 256,
        resolveUSBDevice: @escaping @Sendable (String) -> CDCPortCandidate? = { _ in nil }
    ) {
        self.path = path
        self.systemCalls = systemCalls
        self.resolveUSBDevice = resolveUSBDevice
        self.startsReadLoop = startsReadLoop
        self.ownershipLeaseDirectory = ownershipLeaseDirectory
        precondition(byteBufferCapacity > 0)
        self.writeTimeout = writeTimeout
        var continuation: AsyncStream<Data>.Continuation?
        self.bytes = AsyncStream(bufferingPolicy: .bufferingOldest(byteBufferCapacity)) { captured in
            continuation = captured
        }
        self.byteContinuation = continuation!
        self.byteContinuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.close() }
        }
    }

    public func open() async throws {
        let preparedLease = try prepareOwnershipLease()
        let ownershipLease = preparedLease.lease
        let openingUSBDevice = resolveUSBDevice(path)
        let opened = systemCalls.open(path)
        let descriptor = opened.descriptor
        guard descriptor >= 0 else {
            discardOwnershipLeaseAfterFailedOpen(preparedLease)
            throw POSIXCDCConnectionError.openFailed(path)
        }

        if let errorCode = systemCalls.setExclusive(descriptor) {
            systemCalls.close(descriptor)
            discardOwnershipLeaseAfterFailedOpen(preparedLease)
            throw POSIXCDCConnectionError.exclusiveAccessFailed(path, errorCode)
        }

        if let errorCode = systemCalls.configureRawMode(descriptor) {
            systemCalls.close(descriptor)
            discardOwnershipLeaseAfterFailedOpen(preparedLease)
            throw POSIXCDCConnectionError.configureFailed(errorCode)
        }
        if let errorCode = systemCalls.setDTRAndRTS(descriptor) {
            systemCalls.close(descriptor)
            discardOwnershipLeaseAfterFailedOpen(preparedLease)
            throw POSIXCDCConnectionError.configureFailed(errorCode)
        }
        systemCalls.flushInput(descriptor)
        // If the serial port re-enumerates during open, the USB node cannot be matched to the file descriptor.
        let confirmedUSBDevice = openingUSBDevice == resolveUSBDevice(path) ? openingUSBDevice : nil
        let teardown = CDCDescriptorTeardown()
        let readLoop = startsReadLoop ? makeReadLoop(descriptor, teardown: teardown) : nil
        lock.withLock {
            connectionGeneration &+= 1
            fileDescriptor = descriptor
            openedUSBDevice = confirmedUSBDevice
            descriptorTeardown = teardown
            readSource = readLoop?.source
            readPollTimer = readLoop?.pollTimer
            self.ownershipLease = ownershipLease
            releasesOwnershipLease = preparedLease.releasesOnClose
        }
        readLoop?.source.resume()
        readLoop?.pollTimer.resume()
    }

    /// Returns once the descriptor is closed: exclusive access and DTR are released, so the same path can be reopened at once.
    public func close() async {
        let teardown = lock.withLock { () -> CDCDescriptorTeardown? in
            closeLocked(cause: .explicitClose)
            return descriptorTeardown
        }
        await teardown?.wait()
    }

    private func closeLocked(cause: CDCConnectionCloseCause) {
        let wasOpen = fileDescriptor >= 0
        let generation = connectionGeneration
        let detail = terminalError.map { String(describing: $0) } ?? ""
        let descriptor = fileDescriptor
        let lease = ownershipLease
        let releasesLease = releasesOwnershipLease
        let source = readSource
        fileDescriptor = -1
        ownershipLease = nil
        releasesOwnershipLease = true
        readSource = nil
        readPollTimer?.cancel()
        readPollTimer = nil
        let releaseLease = {
            if releasesLease {
                lease?.release()
            } else {
                lease?.endBorrowing()
            }
        }
        if wasOpen, let descriptorTeardown {
            // The descriptor must stay open while the read source is registered; its cancel handler closes it.
            // Without a read source the teardown runs here.
            descriptorTeardown.arm { [systemCalls, byteContinuation] in
                systemCalls.close(descriptor)
                releaseLease()
                byteContinuation.finish()
            }
            if let source {
                source.cancel()
            } else {
                descriptorTeardown.run()
            }
        } else {
            releaseLease()
            // A connection that was opened ends its byte stream through the descriptor teardown.
            if descriptorTeardown == nil { byteContinuation.finish() }
        }
        if wasOpen {
            Self.logger.notice(
                "link.close gen=\(generation) cause=\(cause.rawValue, privacy: .public) detail=\(detail, privacy: .public)"
            )
        }
    }

    public func takeLastWriteMetrics() -> CDCWriteMetrics? {
        lock.withLock {
            defer { lastWriteMetrics = nil }
            return lastWriteMetrics
        }
    }

    public func write(_ data: Data) async throws {
        let cancellation = CDCWriteCancellation()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let physical = enqueueWrite(data, validation: { true }) { continuation.resume(with: $0) }
                cancellation.install { physical.cancel() }
            }
        } onCancel: { cancellation.cancel() }
    }

    @discardableResult
    func enqueueWrite(
        _ data: Data,
        validation: @escaping @Sendable () -> Bool,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) -> CDCWriteCancellation {
        let cancellation = CDCWriteCancellation()
        let job = CDCPendingWrite(
            data: data, generation: lock.withLock { connectionGeneration },
            startedAt: DispatchTime.now().uptimeNanoseconds, validation: validation
        )
        job.completion = completion
        cancellation.install { [weak self, weak job] in
            guard let self, let job else { return }
            job.cancel()
            self.writeQueue.async {
                if self.activeWriteJob === job { self.performWriteJob(job) }
            }
        }
        writeQueue.async { [self] in
            guard pendingWriteJobs.count + (activeWriteJob == nil ? 0 : 1) < 64 else {
                completion(.failure(CDCWriterError.waiterCapacityExceeded)); return
            }
            pendingWriteJobs.append(job)
            drainWriteJobs()
        }
        return cancellation
    }

    private func drainWriteJobs() {
        guard activeWriteJob == nil, !pendingWriteJobs.isEmpty else { return }
        let job = pendingWriteJobs.removeFirst()
        activeWriteJob = job
        job.deadline = ContinuousClock.now.advanced(by: writeTimeout)
        performWriteJob(job)
    }

    private func performWriteJob(_ job: CDCPendingWrite) {
        guard activeWriteJob === job else { return }
        while true {
            let servicedAt = DispatchTime.now().uptimeNanoseconds
            if let previous = job.lastAttemptAt, servicedAt > previous {
                let gap = servicedAt - previous
                if gap > 2_000_000_000 {
                    if !job.schedulingGraceUsed {
                        job.deadline = ContinuousClock.now.advanced(by: writeTimeout)
                        job.schedulingGraceUsed = true
                        let gapMilliseconds = gap / 1_000_000
                        Self.logger.notice("HostLink write scheduling gap_ms=\(gapMilliseconds)")
                    }
                } else {
                    job.servicedNanoseconds &+= gap
                }
            }
            job.lastAttemptAt = servicedAt
            if job.isCancelled {
                finishWriteJob(job, result: .failure(CancellationError()), close: job.offset > 0)
                return
            }
            if job.offset == 0, !job.validation() {
                finishWriteJob(job, result: .failure(CDCTransportError.staleWrite), close: false)
                return
            }
            let step: Result<(count: Int, errorCode: Int32), POSIXCDCConnectionError> = lock.withLock {
                if let terminalError { return .failure(terminalError) }
                guard fileDescriptor >= 0, connectionGeneration == job.generation else { return .failure(.notOpen) }
                guard job.servicedNanoseconds < 10_000_000_000,
                      let deadline = job.deadline, ContinuousClock.now < deadline else {
                    return .success((-1, ETIMEDOUT))
                }
                if job.offset == job.data.count { return .success((0, 0)) }
                let began = DispatchTime.now().uptimeNanoseconds
                let result = job.data.withUnsafeBytes { buffer in
                    systemCalls.write(fileDescriptor, UnsafeRawBufferPointer(rebasing: buffer[job.offset...]))
                }
                job.syscallNanoseconds &+= DispatchTime.now().uptimeNanoseconds - began
                return .success(result)
            }
            let outcome: (count: Int, errorCode: Int32)
            switch step {
            case .failure(let error):
                finishWriteJob(job, result: .failure(error), close: false); return
            case .success(let value): outcome = value
            }
            if job.offset == job.data.count {
                finishWriteJob(job, result: .success(()), close: false); return
            }
            if outcome.count > 0 {
                job.offset += outcome.count
                job.deadline = ContinuousClock.now.advanced(by: writeTimeout)
                if job.offset >= job.data.count {
                    finishWriteJob(job, result: .success(()), close: false); return
                }
                continue
            }
            if outcome.count < 0 && (outcome.errorCode == EAGAIN || outcome.errorCode == EINTR) {
                job.eagainCount += 1
                let retryStarted = DispatchTime.now().uptimeNanoseconds
                writeQueue.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self, weak job] in
                    guard let self, let job, self.activeWriteJob === job else { return }
                    job.sleepNanoseconds &+= DispatchTime.now().uptimeNanoseconds - retryStarted
                    self.performWriteJob(job)
                }
                return
            }
            if outcome.errorCode == ETIMEDOUT {
                finishWriteJob(job, result: .failure(POSIXCDCConnectionError.writeTimedOut), close: true)
                return
            }
            finishWriteJob(job, result: .failure(POSIXCDCConnectionError.writeFailed(
                outcome.count == 0 ? EIO : outcome.errorCode)), close: true)
            return
        }
    }

    private func finishWriteJob(
        _ job: CDCPendingWrite,
        result: Result<Void, Error>,
        close: Bool
    ) {
        let finishedAt = DispatchTime.now().uptimeNanoseconds
        recordWriteMetrics(job, finishedAt: finishedAt)
        activeWriteJob = nil
        if close {
            let cause: CDCConnectionCloseCause = job.isCancelled ? .cancelled : .writeError
            lock.withLock { closeLocked(cause: cause) }
        }
        job.completion(result)
        if close {
            failPendingWriteJobs(result)
        } else {
            drainWriteJobs()
        }
    }

    private func failPendingWriteJobs(_ result: Result<Void, Error>) {
        let pending = pendingWriteJobs
        pendingWriteJobs.removeAll()
        for job in pending {
            job.completion(result)
        }
    }

    private func recordWriteMetrics(_ job: CDCPendingWrite, finishedAt: UInt64) {
        lock.withLock {
            lastWriteMetrics = CDCWriteMetrics(
                startedAtNanoseconds: job.startedAt,
                finishedAtNanoseconds: finishedAt,
                syscallNanoseconds: job.syscallNanoseconds,
                sleepNanoseconds: job.sleepNanoseconds,
                eagainCount: job.eagainCount,
                byteCount: job.offset
            )
        }
    }

    /// A read loop that is built but not started. The descriptor is closed only in the read source's cancel handler:
    /// closing it before cancelling makes libdispatch report "monitored resource vanished before the source cancel
    /// handler was invoked", and when the next open reuses the same descriptor number the new source can sit on a stale
    /// registration, leaving only the fallback poll to read.
    private func makeReadLoop(
        _ descriptor: Int32,
        teardown: CDCDescriptorTeardown
    ) -> (source: DispatchSourceRead, pollTimer: DispatchSourceTimer) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.drainReads(descriptor)
        }
        source.setCancelHandler { teardown.run() }
        // Fallback polling: neither a tty's EOF nor a test double's fake fd is guaranteed to trigger the read source.
        // Polling likewise runs on the read queue and does not occupy the cooperative pool; normal data is still woken immediately by the source.
        let pollTimer = DispatchSource.makeTimerSource(queue: readQueue)
        pollTimer.schedule(
            deadline: .now() + .milliseconds(50),
            repeating: .milliseconds(50),
            leeway: .milliseconds(10)
        )
        pollTimer.setEventHandler { [weak self] in
            self?.drainReads(descriptor)
        }
        return (source, pollTimer)
    }
    private func drainReads(_ descriptor: Int32) {
        for _ in 0..<16 {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let result: (count: Int, errorCode: Int32)? = lock.withLock {
                guard fileDescriptor == descriptor else { return nil }
                return buffer.withUnsafeMutableBytes { systemCalls.read(descriptor, $0) }
            }
            guard let result else { return }
            if result.count > 0 {
                switch byteContinuation.yield(Data(buffer.prefix(result.count))) {
                case .enqueued:
                    continue
                case .dropped:
                    lock.withLock {
                        terminalError = .receiveBufferOverflow
                        closeLocked(cause: .receiveBufferOverflow)
                    }
                    return
                case .terminated:
                    return
                @unknown default:
                    return
                }
            }
            if result.count < 0 && (result.errorCode == EAGAIN || result.errorCode == EINTR) {
                return
            }
            lock.withLock {
                closeLocked(cause: result.count == 0 ? .endOfStream : .readError)
            }
            return
        }
    }

    deinit {
        lock.withLock { closeLocked(cause: .deinitialized) }
    }

    private func prepareOwnershipLease() throws -> (
        lease: POSIXCDCPortOwnershipLease,
        acquiredForOpen: Bool,
        releasesOnClose: Bool
    ) {
        if let prepared = lock.withLock({ () -> (POSIXCDCPortOwnershipLease, Bool)? in
            guard let ownershipLease else { return nil }
            return (ownershipLease, releasesOwnershipLease)
        }) {
            guard prepared.0.matches(portPath: path) else {
                throw POSIXCDCConnectionError.advisoryLockFailed(path, EINVAL)
            }
            return (prepared.0, false, prepared.1)
        }
        let lease = try POSIXCDCPortOwnershipLease.acquire(
            portPath: path,
            lockDirectory: ownershipLeaseDirectory
        )
        return (lease, true, true)
    }

    private func discardOwnershipLeaseAfterFailedOpen(
        _ prepared: (
            lease: POSIXCDCPortOwnershipLease,
            acquiredForOpen: Bool,
            releasesOnClose: Bool
        )
    ) {
        if prepared.acquiredForOpen {
            prepared.lease.release()
            return
        }
        let discardedBorrow = lock.withLock { () -> Bool in
            guard ownershipLease === prepared.lease else { return false }
            ownershipLease = nil
            releasesOwnershipLease = true
            return !prepared.releasesOnClose
        }
        if discardedBorrow { prepared.lease.endBorrowing() }
    }
}

extension POSIXCDCConnection: CDCConnectionOwnershipTransfer {
    func detachOwnershipLease() -> POSIXCDCPortOwnershipLease? {
        lock.withLock {
            let lease = ownershipLease
            ownershipLease = nil
            releasesOwnershipLease = true
            return lease
        }
    }

    func installBorrowedOwnershipLease(_ lease: POSIXCDCPortOwnershipLease) throws {
        guard lease.matches(portPath: path) else {
            throw POSIXCDCConnectionError.advisoryLockFailed(path, EINVAL)
        }
        if lock.withLock({ ownershipLease === lease }) { return }
        try lease.beginBorrowing()
        do {
            try lock.withLock {
                guard ownershipLease == nil else {
                    throw POSIXCDCConnectionError.advisoryLockFailed(path, EBUSY)
                }
                ownershipLease = lease
                releasesOwnershipLease = false
            }
        } catch {
            lease.endBorrowing()
            throw error
        }
    }

    func assumeOwnership(of lease: POSIXCDCPortOwnershipLease) throws {
        guard lease.matches(portPath: path) else {
            throw POSIXCDCConnectionError.advisoryLockFailed(path, EINVAL)
        }
        let endedBorrow = try lock.withLock { () -> Bool in
            guard ownershipLease == nil || ownershipLease === lease else {
                throw POSIXCDCConnectionError.advisoryLockFailed(path, EBUSY)
            }
            let endedBorrow = ownershipLease === lease && !releasesOwnershipLease
            ownershipLease = lease
            releasesOwnershipLease = true
            return endedBorrow
        }
        if endedBorrow { lease.endBorrowing() }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
