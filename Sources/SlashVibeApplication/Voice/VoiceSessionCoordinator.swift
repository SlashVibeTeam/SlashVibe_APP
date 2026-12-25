import Combine
import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Main-thread presentation and platform actions. Capture control owns admission and microphone progress.
@MainActor
public final class VoiceSessionCoordinator: ObservableObject {
    /// Single session snapshot (one user-visible mutation → one commit).
    @Published public private(set) var snapshot: VoiceSessionSnapshot = .idle
    /// Audio level is a high-frequency continuous signal, independent of the state snapshot (consumed by overlay animation, not part of the snapshot).
    @Published public private(set) var audioLevelWindow: [AudioLevelSample] = []

    private let physicalControlSource: any PhysicalControlEventSource
    private let audioInputSource: any AudioInputSource
    nonisolated let control: VoiceCaptureControl
    private let windowSwitcher: (any WindowSwitchPort)?
    private var windowDirections: AsyncStream<WindowSwitchDirection>.Continuation?
    private var windowTask: Task<Void, Never>?
    private let returnKeyHandler: @Sendable () -> Void
    private let stopSessionHandler: @Sendable () -> Void
    private var undoInputInterceptor: (() -> Bool)?
    private let undoTextInputHandler: @Sendable () -> Void
    private let logHandler: @Sendable (String, LogLevel) -> Void
    public var tutorialCompletionHandler: (@MainActor (VoiceSessionCompletion) -> Void)? {
        didSet { updateInterception() }
    }

    private var physicalControlEventTask: Task<Void, Never>?
    private var audioLevelTask: Task<Void, Never>?
    private var physicalControlEventInterceptor: ((PhysicalControlEvent) -> Bool)?
    private var overlayLevelTask: Task<Void, Never>?
    /// Gate switch: when false, physical-control events are not routed and levels do not enter the window.
    /// The event source is an `AsyncStream` (cancelling terminates it permanently), so the consumer task is resident and start/stop only toggles this switch.
    private var isEventRoutingEnabled: Bool { control.isEnabled }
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
    private nonisolated var activeCapture: VoiceCaptureReservation? { control.active }
    /// Maintenance checks the reservation, which can precede or outlive a displayed recording.
    public nonisolated var isBusyForDeviceMaintenance: Bool { control.active != nil }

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
        control = VoiceCaptureControl(
            usageStatsStore: usageStatsStore, historyRecorder: historyRecorder, logHandler: logHandler ?? { _, _ in }
        ) { delegate in
            VoiceCaptureSessionRunner(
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
                logHandler: logHandler ?? { _, _ in },
                audioRecorder: audioRecorder,
                networkInterfaceStatus: networkInterfaceStatus,
                authTokenProvider: authTokenProvider,
                recordingCue: recordingCue,
                delegate: delegate
            )
        }
        self.windowSwitcher = windowSwitcher
        self.returnKeyHandler = returnKeyHandler ?? {}
        self.stopSessionHandler = stopSessionHandler
        self.undoTextInputHandler = undoTextInputHandler ?? {}
        self.logHandler = logHandler ?? { _, _ in }
        // Preserve the capture actor's order across snapshots, terminal events and tutorial teardown.
        control.observe { [weak self] event in
            DispatchQueue.main.async { [weak self] in
                switch event {
                case .snapshot(let snapshot): self?.snapshot = snapshot
                case .completed(let completion, let capture): self?.finishCompletion(completion, capture: capture)
                case .usagePersisted: self?.usageDidPersistSubject.send(())
                case .hostAction(let event, let route, let intercepted):
                    guard let self, control.canRouteHostAction(event, route: route, intercepted: intercepted) else { return }
                    routePhysicalControlEvent(event)
                case .barrier(let continuation): continuation.resume()
                }
            }
        }
    }

    deinit {
        control.setEnabled(false)
        windowTask?.cancel()
        windowDirections?.finish()
        physicalControlEventTask?.cancel()
        audioLevelTask?.cancel()
        overlayLevelTask?.cancel()
    }

    private func startWindowRouting() {
        guard let windowSwitcher, windowDirections == nil else { return }
        let requests = AsyncStream<WindowSwitchDirection>.makeStream(bufferingPolicy: .bufferingOldest(32))
        windowDirections = requests.continuation
        windowTask = Self.routeWindows(requests.stream, through: windowSwitcher, after: windowTask)
    }

    private nonisolated static func routeWindows(
        _ requests: AsyncStream<WindowSwitchDirection>, through windowSwitcher: any WindowSwitchPort,
        after previous: Task<Void, Never>?
    ) -> Task<Void, Never> {
        Task {
            // A preview may still be unwinding across stop/start. The switcher rejects concurrent turns.
            await previous?.value
            for await direction in requests {
                guard !Task.isCancelled else { return }
                _ = await windowSwitcher.switchWindow(direction: direction)
            }
        }
    }

    /// Subscribes to physical-control events + audio levels (called when the gate activates / on lazy activation for trial speaking).
    ///
    /// The consumer task stays resident in-process: the underlying event source is an `AsyncStream`; once the consumer task is cancelled,
    /// the stream terminates permanently, and the task rebuilt by a later `start()` only ever reads an empty stream (the root cause of
    /// hotkeys failing after sign-out/sign-in or after onboarding trial speaking → formal activation). Start/stop semantics are carried by `isEventRoutingEnabled`.
    public func start() {
        guard !isEventRoutingEnabled else { return }
        control.setEnabled(true)
        startWindowRouting()
        if physicalControlEventTask == nil {
            physicalControlEventTask = Task { @VoiceCaptureActor [control, physicalControlSource] in
                for await event in physicalControlSource.events {
                    guard !Task.isCancelled else { return }
                    control.routePhysicalInput(event)
                }
            }
        }
        if audioLevelTask == nil {
            let windows = control.displayLevels.subscribe(.bufferingNewest(1))
            overlayLevelTask = Task { [weak self] in
                for await _ in windows {
                    guard let self, !Task.isCancelled else { return }
                    self.audioLevelWindow = self.displayAudioLevels
                }
            }
            audioLevelTask = Task { @VoiceCaptureActor [control, audioInputSource] in
                for await level in audioInputSource.audioLevels {
                    guard !Task.isCancelled else { return }
                    control.recordAudioLevel(level)
                }
            }
        }
    }

    /// Gate deactivation (sign-out / onboarding incomplete / trial speaking wrap-up): stop routing physical-control events and audio levels.
    /// Revoke the active microphone even when its first snapshot is still queued. Preserve finalization.
    public func stop() {
        guard isEventRoutingEnabled else { return }
        control.setEnabled(false)
        // finish() still delivers buffered turns. Revoke the reader before closing the stream.
        windowTask?.cancel()
        windowDirections?.finish()
        windowDirections = nil
        audioLevelWindow = []
    }

    /// Physical-control event routing (the embedded display interceptor goes first; tests may call it directly).
    /// Events that went through the consumer loop during gate deactivation were already dropped on the loop side; direct callers (tests) are not bound by the gate.
    public func routePhysicalControlEvent(_ event: PhysicalControlEvent) {
        if let physicalControlEventInterceptor, physicalControlEventInterceptor(event) {
            return
        }

        guard activeCapture?.isReserved != true else { return }

        switch event.kind {
        case .toggleDictation, .pushToTalkPressed, .pushToTalkReleased:
            if let take = control.handleRecordingKey(event) {
                Task { await control.start(take) }
            }
        case .pressSecondary:
            if let capture = activeCapture {
                endCapture(id: capture.id)
            } else if !control.hasSession {
                returnKeyHandler()
            }
        case .dismissSelected:
            if activeCapture != nil || control.hasSession {
                cancelCaptureFromOverlay()
            } else {
                stopSessionHandler()
            }
        case .rotaryClockwise, .switchBoardNext, .rotaryCounterClockwise, .switchBoardPrevious:
            let forward = event.kind == .rotaryClockwise || event.kind == .switchBoardNext
            if case .dropped = windowDirections?.yield(forward ? .next : .previous) {
                logHandler("window switch rejected: input queue full", .warning)
            }
        case .pressPrimary:
            returnKeyHandler()
        }
    }

    public func cancelCaptureAndWait(isolation: isolated (any Actor)? = #isolation) async {
        let id = activeCapture?.id
        if let id {
            control.send(.cancel, id: id)
        } else {
            await control.dismissFailure()
        }
        await control.waitForCompletion(id: id)
    }

    public nonisolated func finalizeCaptureFromOverlay() {
        if let capture = activeCapture { endCapture(id: capture.id) }
    }

    public nonisolated func cancelCaptureFromOverlay() {
        if let capture = activeCapture {
            cancelCapture(id: capture.id)
        } else if control.hasSession {
            Task { await control.dismissFailure() }
        }
    }

    /// The embedded display consumes physical-control events first (returns true if consumed).
    public func setPhysicalControlEventInterceptor(
        _ interceptor: ((PhysicalControlEvent) -> Bool)?
    ) {
        physicalControlEventInterceptor = interceptor
        updateInterception()
    }

    private func updateInterception() {
        control.setInterception(physicalControlEventInterceptor != nil || tutorialCompletionHandler != nil,
                                tutorial: tutorialCompletionHandler)
    }

    public func setUndoInputInterceptor(_ interceptor: @escaping () -> Bool) {
        undoInputInterceptor = interceptor
    }

    public func undoCurrentInput() {
        if undoInputInterceptor?() == true { return }
        undoTextInputHandler()
    }
}

extension VoiceSessionCoordinator {
    private func finishCompletion(_ completion: VoiceSessionCompletion, capture: VoiceCaptureReservation) {
        if case .failed(let failure) = completion.kind, failure.isQuotaExhausted { quotaRefusalSubject.send() }
        capture.tutorial?(completion)
        if capture.isOrdinaryDictation { completionSubject.send(completion) }
    }
}

extension VoiceSessionCoordinator: VoiceCapturePort {
    public var completionPublisher: AnyPublisher<VoiceSessionCompletion, Never> {
        completionSubject.eraseToAnyPublisher()
    }

    public func beginCapture(
        source: PhysicalControlSourceKind,
        delivery: VoiceCaptureDelivery,
        isolation: isolated (any Actor)? = #isolation,
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> UUID {
        try control.begin(source: source, delivery: delivery, isolation: isolation, completion: completion)
    }

    public nonisolated func repeatCapturePress(id: UUID) { control.send(.press, id: id) }
    public nonisolated func releaseCapture(id: UUID) { control.send(.release, id: id) }
    public nonisolated func endCapture(id: UUID) { control.send(.end, id: id) }
    public nonisolated func cancelCapture(id: UUID) { control.send(.cancel, id: id) }
    public nonisolated func interruptCapture(id: UUID) { control.send(.interrupt, id: id) }
}
