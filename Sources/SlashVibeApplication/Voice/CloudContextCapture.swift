import Foundation
import SlashVibeDomain

/// A blocking AX call or Vision request can outlive the deadline. The session only
/// awaits this bounded stream, never joins a task running synchronous OS work.
/// The socket delegate and input owner may close this one-shot stream synchronously.
/// Register the reader under the same lock as the first stop reason. A new
/// take can replace the frozen window as soon as teardown returns.
final class CloudContextCapture: @unchecked Sendable {
    struct Snapshot: Sendable {
        var ax: HostScreenTextContext?
        var ocr: HostScreenLineSnapshot?

        func merged(limit: Int) -> String? {
            HostScreenLineMerger.cloudContext(ax: ax, ocr: ocr, limit: limit)
        }
    }

    private enum Result: Sendable {
        case ax(HostScreenTextContext?, Duration)
        case ocr(HostScreenLinesCaptureResult, Duration)
    }

    private let results = AsyncStream<Result>.makeStream(bufferingPolicy: .bufferingOldest(2))
    private let lock = NSLock()
    private var reader: Task<Void, Never>?
    private var reason: String?
    private var diagnostic = "notStarted"

    private var stopReason: String? { lock.withLock { reason } }
    private(set) var summary: String {
        get { lock.withLock { diagnostic } }
        set { lock.withLock { diagnostic = newValue } }
    }

    func finish(transportReady: Bool = false) {
        let task = lock.withLock {
            if reason == nil { reason = transportReady ? "transportReady" : "inputEnded" }
            // Socket readiness and teardown can race. Both must see the
            // reader until cancellation has been requested outside the lock.
            return reader
        }
        task?.cancel()
        results.continuation.finish()
    }

    private func startReader(_ read: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard reason == nil else { return }
            reader = Task { await read() }
        }
    }

    func collect(
        source: any CloudWindowSource,
        ocr: (any CloudWindowOCRSource)?,
        useAX: Bool,
        deadline: ContinuousClock.Instant
    ) async -> Snapshot? {
        let start = ContinuousClock.now
        guard stopReason == nil, deadline > start, useAX || ocr != nil, !Task.isCancelled else {
            summary = stopReason ?? (deadline <= start ? "expired" : "unavailable")
            return nil
        }
        let (stream, sink) = results
        startReader { [self] in
            defer { sink.finish() }
            guard !Task.isCancelled, stopReason == nil, .now < deadline,
                  let region = await source.cloudInputRegion(),
                  !Task.isCancelled, stopReason == nil, .now < deadline else { return }
            let ready = ContinuousClock.now
            await withTaskGroup(of: Result.self) { group in
                if useAX {
                    group.addTask {
                        let text = await source.cloudText(in: region)
                        return .ax(text, ready.duration(to: .now))
                    }
                }
                if let ocr {
                    group.addTask {
                        let lines = await ocr.captureLines(in: region)
                        return .ocr(lines, ready.duration(to: .now))
                    }
                }
                for await result in group {
                    guard !Task.isCancelled, .now < deadline else { break }
                    sink.yield(result)
                }
            }
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            sink.finish()
        }
        defer {
            finish()
            lock.withLock { reader = nil }
            timer.cancel()
        }
        let ms = VoiceCaptureSessionRunner.elapsedMilliseconds(_:)
        var state = "noRegion"
        var result = Snapshot()
        var axStatus = useAX ? "pending" : "off"
        var ocrStatus = ocr == nil ? "off" : "pending"
        for await event in stream {
            state = "complete"
            switch event {
            case .ax(let text, let duration):
                result.ax = text
                axStatus = text.map { snapshot in
                    let size = snapshot.lines.reduce(0) { $0 + $1.unicodeScalars.count }
                    return "\(snapshot.lines.count) axChars=\(size)"
                } ?? "unavailable"
                axStatus += " axMs=\(ms(duration))"
            case .ocr(let outcome, let duration):
                switch outcome {
                case .captured(let snapshot):
                    result.ocr = snapshot
                    let size = snapshot.lines.reduce(0) { $0 + $1.unicodeScalars.count }
                    ocrStatus = "\(snapshot.lines.count) ocrChars=\(size)"
                case .unavailable(let reason):
                    ocrStatus = reason.rawValue
                }
                ocrStatus += " ocrMs=\(ms(duration))"
            }
        }
        let now = ContinuousClock.now
        if let stopReason { state = stopReason } else if now >= deadline { state = "deadline" }
        summary = "\(state) ax=\(axStatus) ocr=\(ocrStatus) captureMs=\(ms(start.duration(to: now)))"
        return Task.isCancelled ? nil : result
    }
}
