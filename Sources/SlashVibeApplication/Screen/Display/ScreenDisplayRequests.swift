import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// A new feed per activation. Voice can refresh the last board without waiting for
/// presentation. Both writers reserve their sequence and publish in one short turn,
/// so a voice refresh cannot resurrect a previous board or consume a forced refresh.
final class ScreenDisplayRequests: Sendable {
    private let lock = NSLock()
    private let requests = EndpointStreamFanout<ScreenDisplay.Request>(retainsLatest: true)
    private let previousSequence: UInt64

    init(after sequence: UInt64) { previousSequence = sequence }

    var content: ScreenDisplay.Content? { requests.retainedValue?.content }
    var sequence: UInt64 { requests.retainedValue?.sequence ?? previousSequence }
    var stream: AsyncStream<ScreenDisplay.Request> { requests.subscribe(.bufferingNewest(1)) }

    func submit(reason: String, force: Bool, content: ScreenDisplay.Content? = nil) {
        lock.withLock {
            let previous = requests.retainedValue
            guard let content = content ?? previous?.content else { return }
            requests.yield(.init(
                sequence: (previous?.sequence ?? previousSequence) &+ 1,
                forceRevision: (previous?.forceRevision ?? 0) &+ (force ? 1 : 0),
                reason: reason, content: content
            ))
        }
    }

    func followVoice(_ voice: any DisplayVoiceStateSource) -> Task<Void, Never> {
        let changes = voice.makeVoiceActivityStream()
        let initial = voice.voiceActivity
        return Task { [weak self] in
            var previous: DisplayVoiceUpdate?
            for await update in changes {
                guard let self, !Task.isCancelled else { return }
                defer { previous = update }
                if previous == nil, update.activity == initial { continue }
                let force = previous?.revision != update.revision
                self.submit(reason: force ? "overlay-phase" : "overlay-update", force: force)
            }
        }
    }
}
