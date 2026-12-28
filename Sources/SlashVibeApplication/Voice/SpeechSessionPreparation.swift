import Foundation
import SlashVibeDomain

/// Starts work that needs neither a live microphone nor a WebSocket. The runner
/// owns this object from the permission gate through request construction.
@VoiceCaptureActor
final class SpeechSessionPreparation {
    let capabilities: Task<SpeechCapabilities, Error>
    let hotWords: Task<[String], Never>
    let target: Task<Void, Never>
    private let capture = CloudContextCapture()
    let settings: VoiceInputSettings
    let route: SpeechEngineRoute
    private let current: @Sendable () -> VoiceInputSettings
    private var window: Task<CloudContextCapture.Snapshot?, Never>?
    private(set) var reason = "disabled"
    private(set) var waitMs = 0

    init(
        settings: VoiceInputSettings,
        route: SpeechEngineRoute,
        current: @escaping @Sendable () -> VoiceInputSettings,
        hotWords: @escaping @Sendable () async -> [String],
        target: (any TranscriptTargetCapturePort)?,
        source: (any SceneEnvironmentSource)?,
        ocr: (any HostScreenLineSource)?,
        allowContext: Bool,
        deadline: ContinuousClock.Instant
    ) {
        self.settings = settings
        self.route = route
        self.current = current
        self.capabilities = Task { try await route.capabilities.load() }
        self.hotWords = Task {
            guard !Task.isCancelled, settings.sendsHotWords, settings.applyingCurrentGrants(current()).hotwords else { return [] }
            return await hotWords()
        }
        let focus = Task {
            guard !Task.isCancelled else { return }
            await target?.captureCurrentTarget()
        }
        self.target = focus
        guard settings.speechEngine == .slashVibeCloud, allowContext,
              settings.cloudAXEnabled || settings.cloudOCREnabled else { return }
        guard settings.recognitionLanguage(using: nil) != nil else {
            reason = "auto"
            return
        }
        guard let source = source as? any CloudWindowSource else {
            reason = "noSource"
            return
        }
        window = Task { [capture] in
            await focus.value
            guard !Task.isCancelled else { return nil }
            let latest = current()
            guard latest.speechEngine == settings.speechEngine,
                  !settings.cloudAXEnabled || latest.cloudAXEnabled,
                  !settings.cloudOCREnabled || latest.cloudOCREnabled else { return nil }
            return await capture.collect(
                source: source, ocr: settings.cloudOCREnabled ? ocr as? any CloudWindowOCRSource : nil,
                useAX: settings.cloudAXEnabled, deadline: deadline
            )
        }
    }

    private(set) var contextChars = 0

    nonisolated func transportReady() { capture.finish(transportReady: true) }

    func finishInput() { capture.finish() }

    func cancel() {
        capabilities.cancel()
        hotWords.cancel()
        target.cancel()
        capture.finish()
        window?.cancel()
    }

    func context(for request: SpeechSessionRequest, caps: SpeechCapabilities) async -> String? {
        guard let window else { return nil }
        defer { self.window = nil }
        guard let limit = caps.asrProvider(forModel: request.model)?.contextLimit(for: request.language) else {
            reason = "unsupported"
            capture.finish()
            window.cancel()
            return nil
        }
        let start = ContinuousClock.now
        let snapshot = await window.value
        waitMs = VoiceCaptureSessionRunner.elapsedMilliseconds(start.duration(to: .now))
        let latest = current()
        guard !Task.isCancelled, latest.speechEngine == settings.speechEngine,
              latest.recognitionLanguage(using: caps) == request.language,
              latest.cloudAXEnabled == settings.cloudAXEnabled, latest.cloudOCREnabled == settings.cloudOCREnabled,
              settings.recognitionLanguage(using: caps) == request.language else {
            reason = "changed"
            return nil
        }
        reason = capture.summary
        let merged = snapshot?.merged(limit: limit)
        contextChars = merged?.unicodeScalars.count ?? 0
        return merged
    }
}
