import Foundation
import SlashVibeDomain

/// One microphone reader and one ordered upload. The lock protects metering and the upload cutoff
/// across both tasks. Neither the recorder nor the network is called with the lock held.
final class DictationAudioBuffer: @unchecked Sendable {
    // Enough for over 40 s at 48 kHz mono s16le, including the frame being sent.
    // A separate frame limit also bounds overhead for unusually small chunks.
    private static let byteLimit = 4 * 1_024 * 1_024
    private let upload = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(4_096))
    private let lock = NSLock()
    private var bytes = 0
    private var pending = 0
    private var peak = 0
    private var accepting = true
    private var sentAt: ContinuousClock.Instant?

    var lastSentAt: ContinuousClock.Instant? { lock.withLock { sentAt } }

    var totalBytes: Int { lock.withLock { bytes } }

    /// Only the local reader consumes the source, including before the handshake and after an upload failure.
    func record(
        _ stream: AsyncThrowingStream<AudioChunk, Error>,
        to recorder: (any DictationAudioRecordingSession)?,
        log: @Sendable (String, LogLevel) -> Void
    ) async -> Bool {
        defer {
            upload.continuation.finish()
            let counts = lock.withLock { (bytes, peak) }
            log("capture drained bytes=\(counts.0) uploadPeakBytes=\(counts.1)", .debug)
        }
        do {
            for try await chunk in stream {
                recorder?.append(chunk.data)
                if !enqueue(chunk.data) {
                    log("audio upload buffer exhausted; continuing local recording", .warning)
                    stopUpload()
                }
            }
            return true
        } catch {
            log("audio capture stream failed", .error)
            stopUpload()
            return false
        }
    }

    /// False only on the first overflow. A terminated upload has no consumer and needs no further buffering.
    private func enqueue(_ data: Data) -> Bool {
        lock.withLock {
            bytes += data.count
            guard accepting else { return true }
            guard data.count <= Self.byteLimit - pending else { return false }
            pending += data.count
            peak = max(peak, pending)
            if case .dropped = upload.continuation.yield(data) { return false }
            return true
        }
    }

    func send(to client: any SpeechSessionClient) async throws {
        for await data in upload.stream {
            guard lock.withLock({ accepting }) else { break }
            try Task.checkCancellation()
            try await client.send(pcm: data)
            lock.withLock {
                pending -= data.count
                sentAt = .now
            }
        }
        try Task.checkCancellation()
        guard lock.withLock({ accepting && pending == 0 }) else {
            throw SpeechSessionStartError.connectionLost
        }
    }

    func stopUpload() {
        lock.withLock { accepting = false }
        upload.continuation.finish()
    }
}
