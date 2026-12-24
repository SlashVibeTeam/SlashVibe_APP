import Combine
import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Master controller of the recording input pipeline: physical-control events → session runner, single snapshot publication + an independent audio level stream.
@MainActor
public final class VoiceSessionCoordinator: ObservableObject {
    private static let audioLevelWindowSize = 24
    private static let audioLevelUIUpdateMinimumInterval: TimeInterval = 0.05

    /// Single session snapshot (one user-visible mutation → one commit).
    @Published public private(set) var snapshot: VoiceSessionSnapshot = .idle
    /// Audio level is a high-frequency continuous signal, independent of the state snapshot (consumed by overlay animation, not part of the snapshot).
    @Published public private(set) var audioLevelWindow: [AudioLevelSample] = []

    private let physicalControlSource: any PhysicalControlEventSource
    private let audioInputSource: any AudioInputSource
    private let speechSessionStarter: any SpeechSessionStarter
    private let capabilitiesProvider: any SpeechCapabilitiesSource
    private let transcriptPublisher: any TranscriptPublishPort
    private let transcriptTargetCapturer: (any TranscriptTargetCapturePort)?
    private let sceneEnvironmentCapturer: (any SceneEnvironmentSource)?
    private let screenLineCapturer: (any HostScreenLineSource)?
    private let sceneClassifier: any SceneClassifier
    private let settingsProvider: @Sendable () -> VoiceInputSettings
    private let hotWordsProvider: @Sendable () async -> [String]
    private let sleepClock: any SleepClock
    private let minimumRecordingDuration: Duration
    private let windowSwitcher: (any WindowSwitchPort)?
    private let returnKeyHandler: @Sendable () -> Void
    private let stopSessionHandler: @Sendable () -> Void
    private var undoInputInterceptor: (@MainActor () -> Bool)?
    private let undoTextInputHandler: @Sendable () -> Void
    private let usageStatsStore: any UsageStatsStore
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private let audioRecorder: (any DictationAudioRecorder)?
    /// Delivery port for device alert sounds; nil when the host has no device to notify.
    private let recordingCue: (any DictationRecordingCuePort)?
    /// Class-A preflight dependencies: network interface state (resident monitor) and whether local credentials are held; nil = no preflight.
    private let networkInterfaceStatus: (any NetworkInterfaceStatusSource)?
    private let authTokenProvider: (any AuthTokenSource)?
    public var tutorialCompletionHandler: (@MainActor (VoiceSessionCompletion) -> Void)?

    private let historyRecorder: (any DictationSessionRecorder)?

    private lazy var runner: VoiceCaptureSessionRunner = {
        // @Sendable closures cannot capture self directly; logHandler has been copied beforehand
        let logHandler = self.logHandler
        return VoiceCaptureSessionRunner(
            audioInputSource: audioInputSource,
            speechSessionStarter: speechSessionStarter,
            capabilitiesProvider: capabilitiesProvider,
            transcriptPublisher: transcriptPublisher,
            transcriptTargetCapturer: transcriptTargetCapturer,
            settingsProvider: settingsProvider,
            hotWordsProvider: hotWordsProvider,
            sceneEnvironmentCapturer: sceneEnvironmentCapturer,
            screenLineCapturer: screenLineCapturer,
            sceneClassifier: sceneClassifier,
            sleepClock: sleepClock,
            minimumRecordingDuration: minimumRecordingDuration,
            logHandler: logHandler,
            audioRecorder: audioRecorder,
            networkInterfaceStatus: networkInterfaceStatus,
            authTokenProvider: authTokenProvider,
            recordingCue: recordingCue,
            delegate: self
        )
    }()

    private var physicalControlEventTask: Task<Void, Never>?
    private var audioLevelTask: Task<Void, Never>?
    private var physicalControlEventInterceptor: (@MainActor @Sendable (PhysicalControlEvent) -> Bool)?
    private var lastAudioLevelPublishAt: Date = .distantPast
    /// Gate switch: when false, physical-control events are not routed and levels do not enter the window.
    /// The event source is an `AsyncStream` (cancelling terminates it permanently), so the consumer task is resident and start/stop only toggles this switch.
    private var isEventRoutingEnabled = false
    private let completionSubject = PassthroughSubject<VoiceSessionCompletion, Never>()
    private let quotaRefusalSubject = PassthroughSubject<Void, Never>()
    private let usageDidPersistSubject = PassthroughSubject<Void, Never>()

    public var usageDidPersistPublisher: AnyPublisher<Void, Never> {
        usageDidPersistSubject.eraseToAnyPublisher()
    }

    /// A session the backend's quota gate refused (`SpeechFailure.isQuotaExhausted`), the device tutorial's included
    /// (docs/modules/Account/account-api.md "Speech quota gate").
    public var quotaRefusalPublisher: AnyPublisher<Void, Never> {
        quotaRefusalSubject.eraseToAnyPublisher()
    }
    /// Reservation and physical input share the same synchronous owner. A key-up can arrive
    /// before startup gets its first turn, and an old key-up has no authority over a new capture.
    private var activeCapture: Capture?

    public var isBusyForDeviceMaintenance: Bool { activeCapture != nil }

    private final class Capture {
        let id = UUID()
        let requestedAt = Date()
        let source: PhysicalControlSourceKind
        let delivery: VoiceCaptureDelivery
        let completion: (@MainActor (VoiceSessionCompletion) -> Void)?
        let tutorial: (@MainActor (VoiceSessionCompletion) -> Void)?
        var started = false
        var pending: [CaptureCommand] = []
        var draining = false
        var termination: Task<Void, Never>?

        init(
            source: PhysicalControlSourceKind,
            delivery: VoiceCaptureDelivery,
            completion: (@MainActor (VoiceSessionCompletion) -> Void)?,
            tutorial: (@MainActor (VoiceSessionCompletion) -> Void)?
        ) {
            self.source = source
            self.delivery = delivery
            self.completion = completion
            self.tutorial = tutorial
        }
    }

    private enum CaptureCommand: Equatable { case press, release, end }

    public init(
        physicalControlSource: any PhysicalControlEventSource,
        audioInputSource: any AudioInputSource,
        speechSessionStarter: any SpeechSessionStarter,
        capabilitiesProvider: any SpeechCapabilitiesSource,
        transcriptPublisher: any TranscriptPublishPort,
        transcriptTargetCapturer: (any TranscriptTargetCapturePort)? = nil,
        settingsProvider: @escaping @Sendable () -> VoiceInputSettings,
        hotWordsProvider: @escaping @Sendable () async -> [String] = { [] },
        sceneEnvironmentCapturer: (any SceneEnvironmentSource)? = nil,
        screenLineCapturer: (any HostScreenLineSource)? = nil,
        sceneClassifier: any SceneClassifier,
        windowSwitcher: (any WindowSwitchPort)? = nil,
        returnKeyHandler: (@Sendable () -> Void)? = nil,
        undoTextInputHandler: (@Sendable () -> Void)? = nil,
        stopSessionHandler: @escaping @Sendable () -> Void = {},
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil,
        usageStatsStore: any UsageStatsStore,
        audioRecorder: (any DictationAudioRecorder)? = nil,
        historyRecorder: (any DictationSessionRecorder)? = nil,
        networkInterfaceStatus: (any NetworkInterfaceStatusSource)? = nil,
        authTokenProvider: (any AuthTokenSource)? = nil,
        recordingCue: (any DictationRecordingCuePort)? = nil,
        sleepClock: any SleepClock = ContinuousSleepClock(),
        minimumRecordingDuration: Duration = .milliseconds(500)
    ) {
        self.physicalControlSource = physicalControlSource
        self.audioInputSource = audioInputSource
        self.speechSessionStarter = speechSessionStarter
        self.capabilitiesProvider = capabilitiesProvider
        self.transcriptPublisher = transcriptPublisher
        self.transcriptTargetCapturer = transcriptTargetCapturer
        self.sceneEnvironmentCapturer = sceneEnvironmentCapturer
        self.screenLineCapturer = screenLineCapturer
        self.sceneClassifier = sceneClassifier
        self.settingsProvider = settingsProvider
        self.hotWordsProvider = hotWordsProvider
        self.sleepClock = sleepClock
        self.minimumRecordingDuration = minimumRecordingDuration
        self.windowSwitcher = windowSwitcher
        self.returnKeyHandler = returnKeyHandler ?? {}
        self.stopSessionHandler = stopSessionHandler
        self.undoTextInputHandler = undoTextInputHandler ?? {}
        self.logHandler = logHandler ?? { _, _ in }
        self.usageStatsStore = usageStatsStore
        self.audioRecorder = audioRecorder
        self.historyRecorder = historyRecorder
        self.networkInterfaceStatus = networkInterfaceStatus
        self.authTokenProvider = authTokenProvider
        self.recordingCue = recordingCue
    }

    deinit {
        physicalControlEventTask?.cancel()
        audioLevelTask?.cancel()
    }

    /// Subscribes to physical-control events + audio levels (called when the gate activates / on lazy activation for trial speaking).
    ///
    /// The consumer task stays resident in-process: the underlying event source is an `AsyncStream`; once the consumer task is cancelled,
    /// the stream terminates permanently, and the task rebuilt by a later `start()` only ever reads an empty stream (the root cause of
    /// hotkeys failing after sign-out/sign-in or after onboarding trial speaking → formal activation). Start/stop semantics are carried by `isEventRoutingEnabled`.
    public func start() {
        guard !isEventRoutingEnabled else { return }
        isEventRoutingEnabled = true
        if physicalControlEventTask == nil {
            physicalControlEventTask = Task { [weak self, physicalControlSource] in
                for await event in physicalControlSource.events {
                    // The gate is decided on the consumer side: the event stream is consumed continuously, and events during deactivation are simply dropped.
                    guard let self, self.isEventRoutingEnabled else { continue }
                    self.routePhysicalControlEvent(event)
                }
            }
        }
        if audioLevelTask == nil {
            audioLevelTask = Task { [weak self, audioInputSource] in
                for await level in audioInputSource.audioLevels {
                    self?.recordAudioLevel(level)
                }
            }
        }
    }

    /// Gate deactivation (sign-out / onboarding incomplete / trial speaking wrap-up): stop routing physical-control events and audio levels.
    /// An in-progress session is wrapped up by the caller first via `cancelCaptureFromOverlay()`.
    public func stop() {
        guard isEventRoutingEnabled else { return }
        isEventRoutingEnabled = false
        if let capture = activeCapture, !capture.started { terminate(capture, interrupted: false) }
        audioLevelWindow = []
    }

    /// Physical-control event routing (the embedded display interceptor goes first; tests may call it directly).
    /// Events that went through the consumer loop during gate deactivation were already dropped on the loop side; direct callers (tests) are not bound by the gate.
    public func routePhysicalControlEvent(_ event: PhysicalControlEvent) {
        if let physicalControlEventInterceptor, physicalControlEventInterceptor(event) {
            return
        }

        guard activeCapture?.completion == nil else { return }

        switch event.kind {
        case .pushToTalkPressed:
            if let capture = activeCapture {
                if capture.source == event.source { repeatCapturePress(id: capture.id) }
            } else {
                reserve(source: event.source, delivery: .focusedInput, completion: nil)
            }
        case .pushToTalkReleased:
            if let capture = activeCapture, capture.source == event.source {
                releaseCapture(id: capture.id)
            }
        case .pressSecondary:
            if let capture = activeCapture {
                endCapture(id: capture.id)
            } else if !runner.hasActiveSession {
                returnKeyHandler()
            }
        case .dismissSelected:
            if activeCapture != nil || runner.hasActiveSession {
                cancelCaptureFromOverlay()
            } else {
                stopSessionHandler()
            }
        case .rotaryClockwise, .switchBoardNext:
            if let windowSwitcher {
                Task { _ = await windowSwitcher.switchWindow(direction: .next) }
            }
        case .rotaryCounterClockwise, .switchBoardPrevious:
            if let windowSwitcher {
                Task { _ = await windowSwitcher.switchWindow(direction: .previous) }
            }
        case .pressPrimary:
            returnKeyHandler()
        }
    }

    public func cancelCaptureAndWait() async {
        guard let capture = activeCapture else { return await runner.cancel() }
        await terminate(capture, interrupted: false).value
    }

    public func finalizeCaptureFromOverlay() {
        if let capture = activeCapture { endCapture(id: capture.id) }
    }

    public func cancelCaptureFromOverlay() {
        if let capture = activeCapture {
            cancelCapture(id: capture.id)
        } else if runner.hasActiveSession {
            let generation = runner.generation
            Task {
                guard activeCapture == nil, runner.generation == generation else { return }
                await runner.cancel()
            }
        }
    }

    /// The embedded display consumes physical-control events first (returns true if consumed).
    public func setPhysicalControlEventInterceptor(
        _ interceptor: (@MainActor @Sendable (PhysicalControlEvent) -> Bool)?
    ) {
        physicalControlEventInterceptor = interceptor
    }

    public func setUndoInputInterceptor(_ interceptor: @escaping @MainActor () -> Bool) {
        undoInputInterceptor = interceptor
    }

    public func undoCurrentInput() {
        if undoInputInterceptor?() == true { return }
        undoTextInputHandler()
    }

    // MARK: - Audio level

    private func recordAudioLevel(_ level: AudioLevelSample) {
        guard isEventRoutingEnabled, let activeCapture, level.capturedAt >= activeCapture.requestedAt else { return }
        // 50ms throttle: level is a high-frequency signal, and snapshot-level UI refresh does not need the full stream.
        let now = Date()
        guard now.timeIntervalSince(lastAudioLevelPublishAt) >= Self.audioLevelUIUpdateMinimumInterval else {
            return
        }
        lastAudioLevelPublishAt = now

        audioLevelWindow.append(level)
        if audioLevelWindow.count > Self.audioLevelWindowSize {
            audioLevelWindow.removeFirst(audioLevelWindow.count - Self.audioLevelWindowSize)
        }
    }
}

extension VoiceSessionCoordinator: VoiceCaptureSessionRunnerDelegate {
    func captureRunnerDidPublish(_ snapshot: VoiceSessionSnapshot) {
        if snapshot.state == .preparing, let capture = activeCapture, !capture.started {
            capture.started = true
            drainCommands(for: capture)
        }
        self.snapshot = snapshot
    }

    func captureRunnerDidComplete(_ completion: VoiceSessionCompletion) {
        finishCompletion(completion, recordHistory: true)
    }

    func captureRunnerDidCompleteFailure(_ completion: VoiceSessionCompletion) async -> Bool {
        let recorder = activeCapture?.tutorial == nil && activeCapture?.delivery != .screenOther
            ? historyRecorder
            : nil
        finishCompletion(completion, recordHistory: false)
        guard let recorder, let record = await recorder.recordSession(completion) else { return false }
        return await recorder.hasSavedRecording(record)
    }

    private func finishCompletion(_ completion: VoiceSessionCompletion, recordHistory: Bool) {
        let capture = activeCapture
        activeCapture = nil
        if case .failed(let failure) = completion.kind, failure.isQuotaExhausted { quotaRefusalSubject.send() }
        if let tutorial = capture?.tutorial {
            tutorial(completion)
        } else if capture?.delivery != .screenOther {
            recordUsage(completion)
            if recordHistory { recordDictationHistory(completion) }
            completionSubject.send(completion)
        }
        capture?.completion?(completion)
    }

    private func recordUsage(_ completion: VoiceSessionCompletion) {
        if let result = completion.result {
            let wordCount = UsageStatsWordCounter.wordCount(in: result.polished)
            // The stats metric is speaking duration: recording duration takes priority; on the abnormal path where capture never started, fall back to settling wall-clock time.
            let duration = completion.recordingDuration ?? completion.sessionDuration
            Task {
                do {
                    try await usageStatsStore.recordVoiceSession(
                        at: Date(),
                        duration: duration,
                        wordCount: wordCount
                    )
                    usageDidPersistSubject.send(())
                } catch {
                    logHandler("voice usage persistence failed: \(error)", .warning)
                }
            }
        }
    }

    /// Local dictation record (docs/modules/VoiceInput/voice-session-state.md "failure retrieval seam"): terminal state is handed over in full; whether it is stored and in what state is decided by the history coordinator.
    private func recordDictationHistory(_ completion: VoiceSessionCompletion) {
        guard let historyRecorder else { return }
        Task {
            await historyRecorder.recordSession(completion)
        }
    }
}

extension VoiceSessionCoordinator: VoiceCapturePort {
    public var completionPublisher: AnyPublisher<VoiceSessionCompletion, Never> {
        completionSubject.eraseToAnyPublisher()
    }

    public func beginCapture(
        source: PhysicalControlSourceKind,
        delivery: VoiceCaptureDelivery,
        completion: @escaping @MainActor (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> UUID {
        guard isEventRoutingEnabled else { throw .inactive }
        guard activeCapture == nil else { throw .busy }
        return reserve(source: source, delivery: delivery, completion: completion).id
    }

    @discardableResult
    private func reserve(
        source: PhysicalControlSourceKind, delivery: VoiceCaptureDelivery,
        completion: (@MainActor (VoiceSessionCompletion) -> Void)?
    ) -> Capture {
        let capture = Capture(source: source, delivery: delivery, completion: completion,
                              tutorial: delivery == .focusedInput ? tutorialCompletionHandler : nil)
        activeCapture = capture
        audioLevelWindow = []
        lastAudioLevelPublishAt = .distantPast
        Task {
            guard activeCapture === capture, capture.termination == nil else { return }
            runner.isTutorial = capture.tutorial != nil
            await runner.handleKeyDown(source: source, delivery: delivery)
        }
        return capture
    }

    public func repeatCapturePress(id: UUID) { enqueueCapture(.press, id: id) }
    public func releaseCapture(id: UUID) { enqueueCapture(.release, id: id) }
    public func endCapture(id: UUID) { enqueueCapture(.end, id: id) }

    public func cancelCapture(id: UUID) { terminate(id: id, interrupted: false) }
    public func interruptCapture(id: UUID) { terminate(id: id, interrupted: true) }

    private func terminate(id: UUID, interrupted: Bool) {
        guard let capture = activeCapture, capture.id == id else { return }
        if interrupted, capture.started, runner.session?.state == .finalizing { return }
        terminate(capture, interrupted: interrupted)
    }

    /// Cancellation and device loss must be able to preempt startup, upload and finalization.
    @discardableResult
    private func terminate(_ capture: Capture, interrupted: Bool) -> Task<Void, Never> {
        if let termination = capture.termination { return termination }
        if capture.started { runner.revokeDelivery() }
        let task = Task {
            defer { capture.termination = nil }
            guard activeCapture === capture else { return }
            if !capture.started {
                captureRunnerDidComplete(VoiceSessionCompletion(
                    kind: .cancelled, startedAt: capture.requestedAt, sessionDuration: 0, audio: nil
                ))
            } else if interrupted {
                await runner.interrupt()
            } else {
                await runner.cancel()
            }
        }
        capture.termination = task
        return task
    }

    private func enqueueCapture(_ command: CaptureCommand, id: UUID) {
        guard let capture = activeCapture, capture.id == id, capture.termination == nil else { return }
        // Within one capture only the first release can latch and only one stop can take effect.
        guard !capture.pending.contains(command) else { return }
        capture.pending.append(command)
        drainCommands(for: capture)
    }

    private func drainCommands(for capture: Capture) {
        guard capture.started, !capture.draining, !capture.pending.isEmpty else { return }
        capture.draining = true
        Task {
            defer { capture.draining = false }
            while activeCapture === capture, capture.termination == nil, !capture.pending.isEmpty {
                switch capture.pending.removeFirst() {
                case .press: await runner.handleKeyDown(source: capture.source, delivery: capture.delivery)
                case .release: await runner.handleKeyUp()
                case .end: await runner.requestEnd()
                }
            }
        }
    }
}
