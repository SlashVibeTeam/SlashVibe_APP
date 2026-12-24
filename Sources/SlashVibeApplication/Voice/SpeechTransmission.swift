import Foundation

/// A single writer and one waiter per upload or finalize frame. Cancelling closes the wait
/// immediately, even when the transport ignores cancellation and returns much later.
@VoiceCaptureActor
final class SpeechTransmission {
    private let result = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let task: Task<Void, Never>

    init(send: @escaping @Sendable () async throws -> Void, onFailure: @escaping @VoiceCaptureActor () async -> Void) {
        let completion = result.continuation
        task = Task {
            defer { completion.finish() }
            do {
                try Task.checkCancellation()
                try await send()
                if !Task.isCancelled { completion.yield(true) }
            } catch {
                if !Task.isCancelled { await onFailure() }
            }
        }
    }

    func succeeded() async -> Bool {
        var iterator = result.stream.makeAsyncIterator()
        return await iterator.next() == true
    }

    func cancel() {
        task.cancel()
        result.continuation.finish()
    }
}
