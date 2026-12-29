import Foundation
import SlashVibeDomain

/// Stream-replicating distribution of one microphone source (ADR 0008 decision 4): the subscription source of truth is in DeviceMicAccessCoordinator,
/// and this distributor only consumes the roster in its snapshot that subscribes to this source — a non-empty roster edge starts capture, an empty edge stops it. The capture input
/// is already in the subscription format (16 kHz mono S16LE), the read task drains the capture stream at full speed, and the pump takes chunks from the merge cell: when the pump is held up by a submission,
/// the cell keeps only the latest chunk (stale means dropped), and backlog does not propagate back to the capture stream. The pump accumulates 20 ms downstream frames and submits them
/// subscriber by subscriber to the connection service (plugin-link-v1 "audio channel · delivery principles"); the connection service applies in-flight admission to each connection
/// separately, and a slowly-reading connection only drops its own stale frames, without slowing the pump and the other subscribers.
public actor DeviceMicStreamFanout {
    /// Bytes of one downstream frame: 20 ms × the subscription format. Frames are accumulated by byte count, independent of the capture chunk length.
    private static let frameByteCount =
        20 * DeviceMicAudioFormat.linear16Mono16k.sampleRate / 1000
            * DeviceMicAudioFormat.linear16Mono16k.channels * 2

    private let origin: DeviceMicOrigin
    private let micAccess: DeviceMicAccessCoordinator
    private let linkServer: any DevicePluginLinkServerPort
    private let audioInputSource: any AudioInputSource
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private typealias PCM = (data: Data, receivedAt: ContinuousClock.Instant)
    private var captureID: UUID?
    private var observeTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var pumpTask: Task<Void, Never>?

    public init(
        origin: DeviceMicOrigin,
        micAccess: DeviceMicAccessCoordinator,
        linkServer: any DevicePluginLinkServerPort,
        audioInputSource: any AudioInputSource,
        logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        self.origin = origin
        self.micAccess = micAccess
        self.linkServer = linkServer
        self.audioInputSource = audioInputSource
        self.logHandler = logHandler
    }

    /// Snapshots can coalesce while the source starts. Compare capture identities
    /// so a new roster cannot reuse a stream from a disconnected device.
    public func start() async {
        guard observeTask == nil else { return }
        let micAccess = self.micAccess
        observeTask = Task { [weak self] in
            let snapshots = await micAccess.makeSnapshotStream()
            for await _ in snapshots {
                guard let self, !Task.isCancelled else { return }
                await self.reconcileCapture()
            }
        }
    }

    public func stop() async {
        observeTask?.cancel()
        observeTask = nil
        // A start still awaiting its source will release it on return.
        if captureTask != nil { await stopCapture() }
    }

    private func reconcileCapture() async {
        let requested = await micAccess.activeSubscriptions(for: origin).first?.captureID
        guard requested != captureID, !Task.isCancelled else { return }
        await stopCapture()
        guard let id = await micAccess.activeSubscriptions(for: origin).first?.captureID,
              !Task.isCancelled else { return }
        captureID = id
        await startCapture(id)
    }

    /// A start failure only leaves a trace and terminates the subscriptions to this source: the plugin has already received subscribed, and only the termination notification tells it to resubscribe.
    private func startCapture(_ id: UUID) async {
        do {
            let stream = try await audioInputSource.startCapture(sampleRate: 16_000)
            guard await micAccess.activeSubscriptions(for: origin).first?.captureID == id,
                  !Task.isCancelled else {
                await stopCapture()
                return
            }
            // A stopped capture owns its merge cell and partial frame. Neither
            // can be picked up by a later capture of the same source.
            let (chunks, newestPCM) = AsyncStream<PCM>.makeStream(bufferingPolicy: .bufferingNewest(1))
            pumpTask = Task { [weak self] in await self?.runPump(chunks, id: id) }
            captureTask = Task { [weak self] () async in
                var failure: Error?
                do {
                    for try await chunk in stream {
                        newestPCM.yield((chunk.data, .now))
                    }
                } catch {
                    failure = error
                }
                await self?.captureStreamEnded(failure, id: id)
            }
        } catch {
            logHandler("micFanout capture start failed origin=\(origin.rawValue): \(error)", .error)
            await micAccess.endCapture(id, origin: origin, reason: origin.unavailableReason)
            await stopCapture()
        }
    }

    private func stopCapture() async {
        guard captureID != nil else { return }
        captureID = nil
        captureTask?.cancel()
        captureTask = nil
        pumpTask?.cancel()
        pumpTask = nil
        await audioInputSource.stopCapture()
    }

    /// The capture stream ends while subscribers still exist: if interrupted by an audio configuration change, terminate as interrupted, otherwise terminate as this source
    /// unavailable. After termination, the plugin resubscribing restarts capture.
    private func captureStreamEnded(_ error: Error?, id: UUID) async {
        guard !Task.isCancelled else { return }
        let reason: DeviceMicReason =
            (error as? AudioInputCaptureError) == .interruptedByConfigurationChange
            ? .interrupted
            : origin.unavailableReason
        logHandler(
            "micFanout capture ended origin=\(origin.rawValue) reason=\(reason.rawValue) error=\(error.map { String(describing: $0) } ?? "none")",
            .warning)
        await micAccess.endCapture(id, origin: origin, reason: reason)
    }

    private func runPump(_ chunks: AsyncStream<PCM>, id: UUID) async {
        var remainder: [UInt8] = []
        var remainderSince: ContinuousClock.Instant?
        for await chunk in chunks {
            guard !Task.isCancelled else { return }
            var frameStart = remainderSince ?? chunk.receivedAt
            remainder.append(contentsOf: chunk.data)
            while remainder.count >= Self.frameByteCount {
                let frame = Data(remainder.prefix(Self.frameByteCount))
                remainder.removeFirst(Self.frameByteCount)
                // Existing listeners keep their stream. A joiner skips the
                // frame the fanout was already accumulating before its grant.
                let subscriptions = await micAccess.activeSubscriptions(for: origin)
                for grant in subscriptions where grant.captureID == id && grant.beganAt <= frameStart && grant.isActive {
                    guard !Task.isCancelled else { return }
                    await linkServer.sendMicAudio(frame, to: grant)
                }
                frameStart = chunk.receivedAt
            }
            remainderSince = remainder.isEmpty ? nil : frameStart
        }
    }
}
