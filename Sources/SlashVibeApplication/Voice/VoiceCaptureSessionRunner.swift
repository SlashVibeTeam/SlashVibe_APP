import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Source of truth of the single-session state machine (new 6 states + tap/hold latch).
///
/// Trigger semantics (capture-settlement.md "Settlement rules"):
/// - Recording always starts at key down (t0; capture goes first to avoid dropped words).
/// - Screen voice key (`.screen`): key up ≤ 400ms → tap (recording continues, the next key down ends it);
///   if still held when the 400ms timer fires → hold (this key up ends it); if the key-up is lost under hold, a "press again" can end it.
/// - macOS's own trigger: key up ends it, no latch.
///
/// Boundaries (capture-settlement.md "Timeout budget" / "Settlement rules"): maxSession graceful finish (max - settle proactive finalize), very short <500ms discard,
/// empty text ignored, KEY3 cancels an active Screen capture.
@VoiceCaptureActor
final class VoiceCaptureSessionRunner {
    private let router: SpeechEngineRouter
    private let transcriptPublisher: any TranscriptPublishPort
    private let transcriptTargetCapturer: (any TranscriptTargetCapturePort)?
    private let sceneEnvironmentCapturer: (any SceneEnvironmentSource)?
    private let screenLineCapturer: (any HostScreenLineSource)?
    private let sceneClassifier: any SceneClassifier
    private let settingsProvider: @Sendable () -> VoiceInputSettings
    private let hotWordsProvider: @Sendable () async -> [String]
    private let sleepClock: any SleepClock
    private let minimumRecordingDuration: Duration
    private let tapHoldDecisionWindow: Duration
    private let failureRecoveryDelay: Duration
    /// OCR fallback budget for context.asr: when the AX terminal state is empty, only non-empty lines that OCR parses within this time limit
    /// from capture start are sent up as a fallback (client provisional value, adjustable by product).
    private let asrContextFallbackBudget: Duration
    /// Class A precheck "no network interface" (judged from the resident monitor cache); nil = no precheck (test default).
    private let networkInterfaceStatus: (any NetworkInterfaceStatusSource)?
    /// Class A precheck "not signed in" (whether local credentials are held); nil = no precheck (test default).
    private let authTokenProvider: (any AuthTokenSource)?
    private let logHandler: @Sendable (String, LogLevel) -> Void
    /// Text delivery destination of this session; supplied by the caller before each key down starts a session.
    private(set) var delivery: VoiceCaptureDelivery = .focusedInput
    private weak var delegate: (any VoiceCaptureSessionRunnerDelegate)?

    // Runtime state (VoiceCaptureActor serial; generation guards against stale events)
    private(set) var session: VoiceCaptureSession?
    private(set) var generation = 0
    private var activeClient: (any SpeechSessionClient)?
    /// Capture ownership (route preparation, permission gate, start/stop, recording side-channel, metering) is independent of the session state machine.
    private let captureLine: DictationCaptureLine
    private var preparation: SpeechSessionPreparation?
    private var finalText = ""
    private var polishedText: String?
    /// polishDone.changed kept as-is: nil = polishDone not received (not requested / backend not enabled).
    private var polishChanged: Bool?
    /// polishDone.status kept as-is: nil = polishDone not received; failed = polish failed and degraded.
    private var polishStatus: VoicePolishStatus?
    /// polishDone.errorCode (server failure reason code: timeout/upstream/no_choices/finalize_fallback);
    /// nil when status=ok or polishDone was not received. Also kept in release (consumed by error-level logs and the record page's degradation marker).
    private var polishErrorCode: String?
    /// Session id sent down by the server's opened; carried out with completion at the terminal state and stored in DictationRecord for cross-side correlation.
    /// nil = the session never reached opened (failed before the handshake). Reset on every begin.
    private var serverSessionID: String?
    /// Second-pass conclusion of the latest final frame (whole-session semantics; nil = second pass not triggered; goes into the dictation record).
    private var lastSecondPass: String?
    // MARK: Visual context: capture and delivery of frozen-window OCR lines
    /// Frozen-window capture task; started after the key-down anchor. key-up does not cancel it (the OCR fallback resend window of context.asr,
    /// with the budget guard in deliverASRContext); cancelled on session finalization teardown / new-session begin.
    private var screenLineTask: Task<Void, Never>?
    // MARK: AX screen context (all scenes): one capture, two consumers (context.asr recognition enhancement + sceneContext polish)
    /// AX context capture task; started right after the key-down anchor (before scene determination, independent of the polish chain),
    /// cancelled on input end / teardown.
    private var axContextTask: Task<Void, Never>?
    /// AX capture result (`HostScreenTextContext`: ordered lines + line-level rects);
    /// nil = no AX lines. context.asr gets the full set exclusively, and it serves as the prefix block of the array sent up by sceneContext
    /// (`HostScreenLineMerger`) — both consumers read the same lines (the only capture in this session).
    private var screenTextContext: HostScreenTextContext?
    private var axContentLines: [String]? { screenTextContext?.lines }
    /// Recomputed once when the source result changes; start, update and DEBUG consume the same array.
    private var mergedContextLines: [String]?
    /// AX capture has resolved (success / failure / empty all count) — context.asr is delivered immediately; sceneContext
    /// merged delivery waits for both sources to be ready, to avoid delivering early and losing a source.
    private var axContextFinished = false
    /// Whether context.asr has been sent up (at most once; the single-snapshot invariant, same rule as screenLineDelivered).
    private var asrContextDelivered = false
    /// Capture result (captured or unavailable reason); nil = not yet complete.
    private var screenLineResult: HostScreenLinesCaptureResult?
    /// Moment OCR capture started (anchor of the context.asr fallback budget); nil = capture not started in this session.
    private var screenLineCaptureStartedAt: ContinuousClock.Instant?
    /// Whether lines have been sent up (merged into start or via context.polish); the delivery-side flag of the single-snapshot invariant.
    private var screenLineDelivered = false
    /// User input has ended (overlayStop semantics: hold key-up / tap press again / ✓ / maxSession).
    /// OCR results completing after key-up are discarded and not sent up.
    private var inputEnded = false
    /// Base scene context of this session (scene/appName); reused by start frame construction and visual-line resend.
    /// A resend carries only capture data — the style tier is session-level polish-layer configuration, frozen by the server at handshake, and need not be carried again.
    private var sceneBaseContext: SceneContextPayload?
    private var recordSourceContext: DictationSourceContext?
    private var endRequestedBeforeReady = false
    private var currentTimeouts: SpeechTimeouts?
    /// Class B connection bad-message marker (capture-settlement.md "Failure classification"): only recorded, does not interrupt recording,
    /// stays quiet meanwhile; settled when the user stops. The first marker is kept (later bad messages do not overwrite attribution).
    private var pendingConnectionFailure: SpeechFailure?
    private var confirmedLocalNetworkUnavailable = false
    /// closed received while recording: recognition-interrupted marker — does not stop the mic or prompt; when the user stops, settles with the
    /// recognition-interrupted outcome (takes priority over pendingConnectionFailure).
    private var recognitionInterruptedMark = false
    /// The session.finalize frame has been successfully delivered to the WS. When the settle watchdog fires, it attributes by this:
    /// not delivered = drain/send stuck on a dead link (connection failure); delivered = server finalization lost (recognition timeout).
    private var finalizeFrameSent = false

    // Cancellable task handles
    private var sessionTask: Task<Void, Never>?
    /// Exactly one send owns the connection at a time, PCM first and then finalize.
    private var transmission: SpeechTransmission?
    private var drainTask: Task<Void, Never>?
    private var finalizeRequested = false
    /// Hardware teardown and file settlement must commit once before this runner can be reused.
    private var settling = false
    private var latchTimerTask: Task<Void, Never>?
    private var maxSessionTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    /// Dead-link probe task: active only during finalizing (started by enterFinalizing, cancelled by teardown).
    private var linkProbeTask: Task<Void, Never>?

    init(
        audioInputSource: any AudioInputSource,
        router: SpeechEngineRouter,
        transcriptPublisher: any TranscriptPublishPort,
        transcriptTargetCapturer: (any TranscriptTargetCapturePort)?,
        settingsProvider: @escaping @Sendable () -> VoiceInputSettings,
        hotWordsProvider: @escaping @Sendable () async -> [String] = { [] },
        sceneEnvironmentCapturer: (any SceneEnvironmentSource)? = nil,
        screenLineCapturer: (any HostScreenLineSource)? = nil,
        sceneClassifier: any SceneClassifier,
        sleepClock: any SleepClock,
        minimumRecordingDuration: Duration = .milliseconds(500),
        tapHoldDecisionWindow: Duration = PushToTalkMode.decisionWindow,
        failureRecoveryDelay: Duration = .milliseconds(1400),
        asrContextFallbackBudget: Duration = .seconds(2.5),
        logHandler: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in },
        audioRecorder: (any DictationAudioRecorder)? = nil,
        networkInterfaceStatus: (any NetworkInterfaceStatusSource)? = nil,
        authTokenProvider: (any AuthTokenSource)? = nil,
        recordingCue: (any DictationRecordingCuePort)? = nil,
        delegate: (any VoiceCaptureSessionRunnerDelegate)? = nil
    ) {
        self.router = router
        self.transcriptPublisher = transcriptPublisher
        self.transcriptTargetCapturer = transcriptTargetCapturer
        self.sceneEnvironmentCapturer = sceneEnvironmentCapturer
        self.screenLineCapturer = screenLineCapturer
        self.sceneClassifier = sceneClassifier
        self.settingsProvider = settingsProvider
        self.hotWordsProvider = hotWordsProvider
        self.sleepClock = sleepClock
        self.minimumRecordingDuration = minimumRecordingDuration
        self.tapHoldDecisionWindow = tapHoldDecisionWindow
        self.failureRecoveryDelay = failureRecoveryDelay
        self.asrContextFallbackBudget = asrContextFallbackBudget
        self.logHandler = logHandler
        self.networkInterfaceStatus = networkInterfaceStatus
        self.authTokenProvider = authTokenProvider
        self.delegate = delegate
        self.captureLine = DictationCaptureLine(
            audioInputSource: audioInputSource,
            audioRecorder: audioRecorder,
            sleepClock: sleepClock,
            recordingCue: recordingCue,
            logHandler: logHandler
        )
    }

    // MARK: - PTT trigger

    /// PTT key down. The screen voice key enters the tap/hold latch; a same-source press from a physical control while recording = end signal.
    func handleKeyDown(source: PhysicalControlSourceKind, delivery: VoiceCaptureDelivery = .focusedInput) async {
        guard !settling else { return }
        if session == nil || session?.state == .failed { self.delivery = delivery }
        await transition(from: .keyDown(source: source))
    }

    /// PTT key up. Screen voice key released within 400ms → tap; other sources → end.
    func handleKeyUp() async {
        await transition(from: .keyUp)
    }

    /// The device measured a short press even if the host timer fired during transport.
    func releaseMeasuredTap() {
        guard !settling, let state = session?.state, [.preparing, .connecting, .recording].contains(state) else { return }
        session?.pushToTalkMode = .tap
        latchTimerTask?.cancel()
        latchTimerTask = nil
        commit()
    }

    /// End the current recording (overlay ✓ / board hold key up / tap press again).
    func requestEnd() async {
        await transition(from: .overlayStop)
    }

    /// Cancel (KEY3 / overlay ×): discard and return to idle.
    func cancel() async {
        await transition(from: .overlayCancel)
    }

    func interrupt() async {
        guard !settling, let session, session.state == .preparing || session.state == .connecting || session.state == .recording else { return }
        await fail(.internalError, captureInterrupted: true)
    }

    // MARK: - Transition rules

    private func transition(from event: VoiceCaptureSessionEvent) async {
        guard !settling else { return }
        switch event {
        case .keyDown(let source):
            await transitionKeyDown(source: source)
        case .keyUp:
            await transitionKeyUp()
        case .overlayStop:
            await transitionOverlayStop()
        case .overlayCancel:
            await transitionOverlayCancel()

        case .permissionDenied:
            await fail(.permissionDenied)
        case .captureStartFailed:
            await fail(.internalError)
        case .capsLoaded:
            guard let session else { return }
            if session.state == .preparing {
                commit(state: .connecting)
            } else if session.state != .finalizing || !endRequestedBeforeReady {
                return
            }
        case .capsFailed(let error):
            await markConnectionFailure(mapCapabilitiesFailure(error))
        case .sessionStarted(let client, let endRequestedBeforeReady):
            await transitionSessionStarted(client: client, endRequestedBeforeReady: endRequestedBeforeReady)
        case .sessionStreamMissing:
            await fail(.internalError)
        case .sessionStartFailed(let error):
            // User already stopped (finalizing) → settle immediately; otherwise class B marker, recording continues, quiet meanwhile
            if session?.state == .finalizing, recognitionInterruptedMark == false {
                await fail(mapStartFailure(error))
            } else {
                await markConnectionFailure(mapStartFailure(error))
            }
        case .latchTimerFired:
            transitionLatchTimerFired()
        case .audioPumpEnded:
            await transitionAudioPumpEnded()

        case .serverFinal(let text):
            transitionServerFinal(text)
        case .serverPolishDone(let polished, let changed, let status, let errorCode):
            transitionServerPolishDone(polished, changed: changed, status: status, errorCode: errorCode)
        case .serverError(let code, let message, let fatal):
            await transitionServerError(code: code, message: message, fatal: fatal)
        case .serverClosed:
            await transitionServerClosed()
        case .serverStreamEnded:
            await transitionServerStreamEnded()

        case .maxSessionDeadline:
            await transitionOverlayStop()
        case .settleTimeout:
            await transitionSettleTimeout()
        case .recoveryTimeout:
            transitionRecoveryTimeout()
        case .linkUnsatisfied:
            await transitionLinkUnsatisfied()
        }
    }

    private func transitionKeyDown(source: PhysicalControlSourceKind) async {
        // Same-source press again of the screen voice key in an active session (preparing/connecting/recording):
        // the end signal in tap mode, and "press again to end" after the key is lost in hold mode.
        if let session,
           Self.usesTapHoldSemantics(source),
           source == session.source,
           session.state == .preparing || session.state == .connecting || session.state == .recording {
            await transition(from: .overlayStop)
            return
        }

        // begin only from idle; failed is auto-cleared to start over (cancel recoveryTask then retry)
        if let session, session.state != .failed { return }
        if session?.state == .failed {
            recoveryTask?.cancel()
            recoveryTask = nil
            self.session = nil
        }
        await begin(source: source)
    }

    private func transitionKeyUp() async {
        guard let session, session.state != .failed else { return }

        if Self.usesTapHoldSemantics(session.source) {
            switch session.pushToTalkMode {
            case nil:
                // Latch undecided: released within 400ms → tap, recording continues, the next key down ends it.
                // a late keyUp after finalizing is a no-op.
                releaseMeasuredTap()
            case .hold:
                await transition(from: .overlayStop)
            case .tap:
                break   // Tap already decided: key up does nothing (ending relies on the next key down)
            }
            return
        }

        // Non-latched source: key up ends it. preparing also counts as ending (finalize right after opened),
        // otherwise the stop intent of a short PTT press would be lost and the session would keep recording once ready.
        if session.state == .preparing || session.state == .recording || session.state == .connecting {
            await transition(from: .overlayStop)
        }
    }

    private func transitionOverlayStop() async {
        guard let session, !inputEnded else { return }
        let gen = generation
        // Input end = sceneContext delivery deadline (scene-routing.md "Delivery window semantics"): merged lines started but not yet delivered
        // (including those completing after key-up) are recorded as discarded and no longer sent up. The OCR capture task keeps running until session finalization
        // (cancelled by teardown) — the OCR fallback of context.asr is allowed to resend after key-up within budget
        // (see deliverASRContext; the server silently ignores late lines arriving after the engine started). AX capture is cancelled
        // at key-up: the cancellation itself is "AX terminal state empty" (deliverASRContext uses it to release the fallback).
        inputEnded = true
        preparation?.finishInput()
        axContextTask?.cancel()
        axContextTask = nil
        // After key-up cancels AX its terminal state is empty: the OCR fallback delivery previously blocked by "wait for AX terminal state"
        // is triggered here (already-landed lines are sent at once; later-landing ones are triggered by finishScreenLineCapture).
        if let client = activeClient {
            deliverASRContext(client: client)
        }
        switch session.state {
        case .recording:
            // Class B marker (recognition interrupted / connection bad message): do not finalize toward a dead session, settle directly by the marker
            if recognitionInterruptedMark {
                await fail(.connectionFailed, recognitionInterrupted: true)
            } else if let failure = pendingConnectionFailure {
                await fail(failure)
            } else {
                guard let client = activeClient else { return }
                enterFinalizing()
                await drainAndFinalize(client: client)
            }
        case .preparing, .connecting:
            // Client not ready yet: remember the end intent; after opened, drain the captured audio and finalize.
            endRequestedBeforeReady = true
            // Tutorial keeps the device stream open until the session handshake
            // finishes. Stopping capture here was dropping almost every 1–2s
            // onboarding take before audio reached ASR.
            guard delivery != .tutorialPreview || pendingConnectionFailure != nil else { return }

            // keyUp goes straight to stop: do not wait for the caps fetch or WS handshake, end the physical capture immediately and enter
            // finalizing (semantics: input ended, processing). Buffered audio is drained by the pump after sessionStarted,
            // and finalize happens only after draining completes (the server ignores late audio after finalization).
            enterFinalizing()
            await captureLine.endCapture()
            guard isCurrent(gen) else { return }
            // Connection already dead (caps / connect failure already marked): the handshake will never arrive, skip finalizing and settle directly
            if let failure = pendingConnectionFailure {
                await fail(failure)
            }
        case .idle, .finalizing, .failed:
            break
        }
    }

    private func transitionOverlayCancel() async {
        guard let session, session.state != .idle else { return }
        if session.state == .failed {
            // The failed attempt already released its resources before handing off history.
            generation += 1
            recoveryTask?.cancel()
            recoveryTask = nil
            commitIdle(userMessage: nil)
            return
        }
        settling = true
        generation += 1
        let gen = generation
        let duration = Date().timeIntervalSince(session.startedAt)
        // Take the recording duration before teardown clears the capture line: afterwards recordedDuration is always nil.
        let recordingDuration = captureLine.recordedDuration
        logHandler("voice session cancelled sessionId=\(serverSessionID ?? "-") duration=\(String(format: "%.3f", duration))s", .notice)

        await teardown()
        await captureLine.discardAudio()
        guard isCurrent(gen) else { return }
        commitIdle(userMessage: nil)
        delegate?.captureRunnerDidComplete(
            VoiceSessionCompletion(
                kind: .cancelled,
                startedAt: session.startedAt,
                sessionDuration: duration,
                recordingDuration: recordingDuration,
                audio: nil,
                serverSessionID: serverSessionID,
                secondPass: lastSecondPass,
                sourceContext: recordSourceContext
            )
        )
    }

    // MARK: - Session orchestration

    private func begin(source: PhysicalControlSourceKind) async {
        let pressed = ContinuousClock.now
        generation += 1
        let gen = generation
        let startedAt = Date()
        session = VoiceCaptureSession(
            source: source,
            state: .preparing,
            pushToTalkMode: nil,
            startedAt: startedAt
        )
        finalText = ""
        polishedText = nil
        polishChanged = nil
        polishStatus = nil
        polishErrorCode = nil
        serverSessionID = nil
        lastSecondPass = nil
        // The previous session's OCR task may still be running under the relaxed key-up semantics (finalization fallback window);
        // terminate it when the new session begins to prevent the frozen window from being bound wrongly (the generation guard is the fallback; cleaned up explicitly here).
        screenLineTask?.cancel()
        screenLineTask = nil
        axContextTask?.cancel()
        axContextTask = nil
        screenTextContext = nil
        mergedContextLines = nil
        axContextFinished = false
        asrContextDelivered = false
        screenLineResult = nil
        screenLineCaptureStartedAt = nil
        screenLineDelivered = false
        inputEnded = false
        sceneBaseContext = nil
        recordSourceContext = nil
        endRequestedBeforeReady = false
        pendingConnectionFailure = nil
        confirmedLocalNetworkUnavailable = false
        recognitionInterruptedMark = false
        finalizeFrameSent = false
        finalizeRequested = false
        currentTimeouts = nil
        activeClient = nil
        captureLine.resetForNewSession()
        commit()

        // Screen voice key: start the tap/hold latch timer (≤400ms decision, earlier than pipeline readiness)
        if Self.usesTapHoldSemantics(source) {
            latchTimerTask?.cancel()
            latchTimerTask = Task { [weak self, sleepClock, tapHoldDecisionWindow] in
                try? await sleepClock.sleep(for: tapHoldDecisionWindow)
                guard let self, self.isCurrent(gen), !Task.isCancelled,
                      let session = self.session,
                      Self.usesTapHoldSemantics(session.source),
                      session.pushToTalkMode == nil
                else { return }
                await self.transition(from: .latchTimerFired)
            }
        }

        // Class A precheck: locally determinable facts, judged at keyDown, prompted immediately, mic not started (capture-settlement.md "Failure classification").
        // Sign-in is only a precondition of SlashVibe Cloud; speech recognition plugins need no account.
        let settings = settingsProvider()
        let route = router.route(for: settings)
        if settings.speechEngine == .slashVibeCloud, let authTokenProvider {
            let credentials = await authTokenProvider.credentialState
            guard isCurrent(gen) else { return }
            if credentials != .present {
                await fail(credentials == .absent ? .loginRequired : .credentialsUnavailable)
                return
            }
        }
        // notReady passes — a false kill costs more than a miss; a real network outage is covered by the class B connect timeout.
        if let networkInterfaceStatus {
            do {
                let status = try await networkInterfaceStatus.currentStatus()
                guard isCurrent(gen) else { return }
                if status == .unsatisfied {
                    confirmedLocalNetworkUnavailable = true
                    await fail(.networkUnavailable)
                    return
                }
            } catch {
                logHandler("network interface status not ready; proceeding", .debug)
            }
        }

        guard isCurrent(gen), session != nil else { return }
        // Capture goes first (inside the capture line: route preparation → permission gate → start capture, retry once on failure → recording side-channel).
        let captureOutcome = await captureLine.begin(
            source: source,
            recordAudio: delivery == .focusedInput,
            sampleRate: settings.sampleRate,
            willStart: {
                self.preparation = SpeechSessionPreparation(
                    settings: settings, route: route, current: self.settingsProvider, hotWords: self.hotWordsProvider,
                    target: self.transcriptTargetCapturer, source: self.sceneEnvironmentCapturer, ocr: self.screenLineCapturer,
                    allowContext: self.delivery == .focusedInput && !self.inputEnded,
                    deadline: pressed.advanced(by: .milliseconds(800))
                )
            },
            onInputLoss: { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                await self.transition(from: .audioPumpEnded)
            },
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return self.isCurrent(gen) && self.session != nil
            }
        )
        guard isCurrent(gen) else { return }
        switch captureOutcome {
        case .permissionDenied:
            await transition(from: .permissionDenied)
            return
        case .captureStartFailed:
            await transition(from: .captureStartFailed)
            return
        case .superseded:
            return
        case .started:
            break
        }

        let audioReady = ContinuousClock.now
        sessionTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSession(gen: gen, pressed: pressed, audioReady: audioReady)
        }
        sessionTask = task
        delegate?.captureRunnerDidStartRecognition(task)
    }

    /// Software identity is independent of polish; web recognition is read only when the user has enabled AX context.
    /// Returns a pure value, committed by the caller after the generation check, to keep a late capture from leaking into a new session.
    private func captureSceneBaseContext(settings: VoiceInputSettings) async -> (source: DictationSourceContext?, payload: SceneContextPayload?) {
        guard delivery == .focusedInput, let capturer = sceneEnvironmentCapturer else { return (nil, nil) }
        let identity = await capturer.captureAppIdentity(includeBrowserURL: settings.useAXApplicationContext)
        let classification = await sceneClassifier.classify(identity: identity)
        let applicationName: String?
        if identity.url != nil {
            applicationName = await sceneClassifier.classify(identity: AppIdentity(
                bundleId: identity.bundleId, displayName: identity.displayName
            )).appName
        } else {
            applicationName = identity.displayName
        }
        let source = DictationSourceResolver.resolve(identity: identity, classification: classification,
                                                     applicationName: applicationName)
        // The full URL and screen body text are not written to records or logs; for unknown websites only the domain is kept. The server still honors the original polish switch.
        let payload = settings.polishEnabled && settings.scenePolishEnabled
            ? SceneContextPayload(scene: classification.scene, appName: classification.appName)
            : nil
        return (source, payload)
    }

    /// Start frozen-window visual capture (in parallel with caps loading / WS handshake).
    /// Eligibility is already decided by the caller (useScreenOCRContext on + a collector exists, decoupled from the polish chain).
    private func startScreenLineCapture(gen: Int) {
        guard let capturer = screenLineCapturer else { return }
        screenLineCaptureStartedAt = ContinuousClock.now
        screenLineTask = Task { [weak self] in
            guard let self else { return }
            let startedAt = ContinuousClock.now
            let result = await capturer.captureLines()
            let elapsedMs = Self.elapsedMilliseconds(startedAt.duration(to: ContinuousClock.now))
            // Late results after a key-up cancel (drop) or after teardown are no longer consumed
            guard !Task.isCancelled, self.isCurrent(gen), self.session != nil else { return }
            self.finishScreenLineCapture(gen: gen, result: result, elapsedMs: elapsedMs)
        }
    }

    /// Start AX screen-context capture (all scenes, in parallel with scene determination / frozen-window OCR).
    /// Eligibility is already decided by the caller (useAXApplicationContext on; the Accessibility authorization is
    /// checked inside the collector, returning nil when unauthorized). The result has two consumers: context.asr immediate delivery
    /// (second-pass recognition) + sceneContext merged delivery (polish).
    private func startAXContextCapture(gen: Int) {
        guard let capturer = sceneEnvironmentCapturer else { return }
        axContextTask = Task { [weak self] in
            guard let self else { return }
            let startedAt = ContinuousClock.now
            let captured = await capturer.captureScreenContext()
            let elapsedMs = Self.elapsedMilliseconds(startedAt.duration(to: ContinuousClock.now))
            // Late results after a key-up cancel and after teardown are no longer consumed
            guard !Task.isCancelled, self.isCurrent(gen), self.session != nil else { return }
            self.finishAXContextCapture(context: captured, elapsedMs: elapsedMs)
        }
    }

    /// AX capture resolved: source lines land (failure / empty = no AX lines, and that terminal state unlocks the OCR fallback decision
    /// of context.asr), then two-way delivery — context.asr is sent up immediately (without waiting for OCR: earlier word extraction =
    /// earlier second-pass vocabulary); sceneContext merged delivery waits for OCR to be ready (or start-frame merging).
    private func finishAXContextCapture(context: HostScreenTextContext?, elapsedMs: Int) {
        screenTextContext = context
        axContextFinished = true
        logHandler(
            "ax context resolved lines=\(axContentLines?.count ?? 0) elapsedMs=\(elapsedMs)",
            .debug
        )
        if let client = activeClient { deliverASRContext(client: client) }
        refreshMergedContext()
        if let client = activeClient { deliverScreenLines(client: client) }
    }

    /// Capture complete: record the result and deliver on a best-effort basis (sceneContext merged lines + the AX-empty fallback of context.asr).
    /// An OCR failure also attempts sceneContext delivery (AX-derived lines as fallback); before both sources are ready, delivery silently waits
    /// and is triggered when the other source completes (same for the start-frame merge path).
    private func finishScreenLineCapture(
        gen: Int,
        result: HostScreenLinesCaptureResult,
        elapsedMs: Int
    ) {
        screenLineResult = result
        refreshMergedContext()
        logHandler("screen OCR resolved outcome=\(result.debugToken) elapsedMs=\(elapsedMs)", .debug)
        if case .captured(let snapshot) = result, inputEnded {
            // Race fallback: when inputEnded being set interleaves with capture completion, sceneContext is discarded and not sent up;
            // the OCR fallback of context.asr is not subject to the key-up deadline (still resent within budget).
            logHandler(
                "screen lines dropped reason=afterKeyUp lines=\(snapshot.lines.count) chars=\(snapshot.charCount)",
                .debug
            )
            if let client = activeClient {
                deliverASRContext(client: client)
            }
            return
        }
        if let client = activeClient {
            deliverASRContext(client: client)
            deliverScreenLines(client: client)
        }
    }

    /// context.asr delivery (source priority): non-empty AX lines are sent as soon as parsed (without waiting for OCR — arrive early, extract words early,
    /// inject the second-pass vocabulary early; key-up deadline); AX terminal state empty → OCR captured
    /// non-empty lines as fallback — OCR results are sent only if produced within asrContextFallbackBudget from capture start, and are not subject to
    /// the key-up deadline (a short session landing before finalization can still resend; the server silently ignores late lines arriving after the engine
    /// started). AX terminal state empty = parsed with no lines (failed/empty/switch off), or a pending capture cancelled at key-up
    /// (single capture; no lines will come after cancellation — the common shape when a short session is cancelled by finalization before AX lands).
    /// At most once; the fallback can only trigger after the AX terminal state, so there is no out-of-order "fallback already sent then an AX line arrives".
    /// Only metering is recorded; the raw screen lines never enter logs (privacy red line).
    private func deliverASRContext(client: any SpeechSessionClient) {
        guard !asrContextDelivered else { return }
        if let lines = axContentLines, !lines.isEmpty {
            guard !inputEnded else { return }
            sendASRContext(client: client, lines: lines, source: "ax")
            return
        }
        guard axContextFinished || inputEnded else { return }
        guard let startedAt = screenLineCaptureStartedAt,
              startedAt.duration(to: .now) <= asrContextFallbackBudget,
              case .captured(let snapshot) = screenLineResult,
              !snapshot.lines.isEmpty else { return }
        sendASRContext(client: client, lines: snapshot.lines, source: "ocr")
    }

    private func sendASRContext(client: any SpeechSessionClient, lines: [String], source: String) {
        asrContextDelivered = true
        logHandler(
            "asr context sent source=\(source) lines=\(lines.count) chars=\(lines.reduce(0) { $0 + $1.count })",
            .info
        )
        // Strong capture: short-lived send task (the protocol is not class-bound so weak is impossible); failures silent (best-effort).
        Task {
            try? await client.sendASRContext(lines: lines)
        }
    }

    private func refreshMergedContext() {
        let ocr: [String]?
        var ocrRects: [[HostScreenRect?]]?
        if case .captured(let snapshot) = screenLineResult {
            ocr = snapshot.lines
            ocrRects = snapshot.lineRects
        } else {
            ocr = nil
        }
        mergedContextLines = HostScreenLineMerger.mergedScreenLines(
            axLines: axContentLines,
            axRects: screenTextContext?.lineRects,
            ocrLines: ocr,
            ocrRects: ocrRects
        )
    }

    /// Merged delivery: AX-derived lines first + OCR lines after form a single screenLines
    /// array, resent via context.polish (best-effort: send failures silent, do not block the main path).
    /// Delivered only when both sources are ready (AX parsed + OCR parsed), at most once; when OCR fails, AX-derived lines are sent as fallback;
    /// when both sources are empty this session has no screen context. Key-up deadline guard: no sending once input has ended.
    private func deliverScreenLines(client: any SpeechSessionClient) {
        guard !inputEnded,
              !screenLineDelivered,
              axContextFinished,
              screenLineResult != nil,
              let base = sceneBaseContext else { return }
        guard let merged = mergedContextLines else { return }
        screenLineDelivered = true
        logHandler(
            "screen lines delivered via=polish lines=\(merged.count) axLines=\(axContentLines?.count ?? 0) chars=\(merged.reduce(0) { $0 + $1.count })",
            .debug
        )
        // Resend pure capture data (scene/appName/screenLines). The server's styleLevel is
        // session-level polish-layer configuration (frozen at handshake); a resend without it does not lose the tier.
        let payload = SceneContextPayload(scene: base.scene, appName: base.appName, screenLines: merged)
        // Strong capture: short-lived send task (the protocol is not class-bound so weak is impossible); failures silent (best-effort resend).
        Task {
            try? await client.replaceSceneContext(with: payload)
        }
    }

    nonisolated static func elapsedMilliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        let milliseconds = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return max(0, Int(clamping: milliseconds))
    }

    private func runSession(gen: Int, pressed: ContinuousClock.Instant, audioReady: ContinuousClock.Instant) async {
        guard isCurrent(gen), session != nil, let preparation else { return }
        await preparation.target.value
        guard isCurrent(gen), session != nil, !Task.isCancelled else { return }
        let grants = preparation.settings.applyingCurrentGrants(settingsProvider())
        var settings = preparation.settings.applying(grants)
        if delivery == .screenOther {
            // Dictation in the Other row fills back the original text and requests no polish; the scene polish context is also no longer sent up.
            settings.polishEnabled = false
        }
        if delivery == .focusedInput, settings.useAXApplicationContext, sceneEnvironmentCapturer != nil {
            startAXContextCapture(gen: gen)
        } else {
            // AX off (or no collector): synthesize a "parsed with no lines" terminal state — the sceneContext delivery guard
            // (send only when both sources are ready) is released by it, so OCR alone can be sent up (same semantics as the degraded path on capture failure).
            axContextFinished = true
        }
        let capturedContext = await captureSceneBaseContext(settings: settings)
        guard isCurrent(gen), session != nil else { return }
        let sceneBase = capturedContext.payload
        sceneBaseContext = sceneBase
        recordSourceContext = capturedContext.source
        // OCR capture is decoupled from the polish chain (symmetric to the AX chain): it looks only at useScreenOCRContext (+ screen recording
        // authorization, checked inside the collector). Two consumers: sceneContext merged lines (still requiring the polish chain on,
        // guarded by sceneBaseContext) + the AX-empty fallback of context.asr (within budget). When off, synthesize a
        // "parsed with no lines" terminal state — the sceneContext delivery guard is released by it, so AX alone can be sent up.
        if settings.useScreenOCRContext {
            settings.useScreenOCRContext = settings.applyingCurrentGrants(settingsProvider()).screenOCR
        }
        if delivery == .focusedInput, settings.useScreenOCRContext, screenLineCapturer != nil {
            startScreenLineCapture(gen: gen)
        } else {
            screenLineResult = .unavailable(.featureDisabled)
        }

        let caps: SpeechCapabilities
        do {
            caps = try await preparation.capabilities.value
        } catch {
            logHandler("capabilities load failed: \(SpeechFailure.logLabel(for: error))", .error)
            guard isCurrent(gen), session != nil else { return }
            await transition(from: .capsFailed(error))
            return
        }
        guard isCurrent(gen), session != nil else { return }

        currentTimeouts = caps.timeouts
        // Both sources (AX + OCR) resolved → merge the array into the start frame (first-priority channel); if either is not ready,
        // start goes first (scene/appName), and once the results are complete they are resent via context.polish (single-snapshot invariant: at most once).
        var initialContext = sceneBase
        if sceneBase != nil,
           axContextFinished,
           screenLineResult != nil,
           !screenLineDelivered {
            if let merged = mergedContextLines {
                screenLineDelivered = true
                logHandler(
                    "screen lines delivered via=start lines=\(merged.count) axLines=\(axContentLines?.count ?? 0) chars=\(merged.reduce(0) { $0 + $1.count })",
                    .debug
                )
                initialContext = SceneContextPayload(scene: sceneBase?.scene ?? .other, appName: sceneBase?.appName, screenLines: merged)
            }
        }
        let sessionHotWords = await preparation.hotWords.value
        guard isCurrent(gen), session != nil else { return }
        let request: SpeechSessionRequest
        do {
            request = try SpeechSessionRequestBuilder.makeRequest(
                caps: caps, settings: settings, hotWords: sessionHotWords, sceneContext: initialContext,
                // Second-pass resource negotiation: declare as soon as context.asr capture will be attempted (either AX or OCR on).
                // The semantics are intent, not success — declared even if authorization fails, the only cost being server-side buffering within the window; if both sources are off
                // context.asr is never sent, and declaring would only make the server wait out the 2s window for nothing.
                asrContextPlanned: settings.useAXApplicationContext || settings.useScreenOCRContext)
        } catch {
            // An unoffered recognition language: nothing can be recognized, so the session settles now, not at key-up.
            // Capabilities can arrive seconds into the recording: what was already said is kept for a manual retry.
            logHandler("speech request rejected before connecting type=\(type(of: error))", .error)
            await fail(error)
            return
        }
        guard isCurrent(gen), session != nil, !Task.isCancelled else { return }
        guard request.sampleRate == settings.sampleRate else {
            logHandler("Recognition does not accept the recording sample rate", .error)
            await transition(from: .sessionStartFailed(SpeechSessionStartError.internalError))
            return
        }
        let context = SpeechStartContext(transportReady: { preparation.transportReady() }) { @VoiceCaptureActor [weak self] in
            guard let self, self.isCurrent(gen) else { throw CancellationError() }
            let text = await preparation.context(for: request, caps: caps)
            guard self.isCurrent(gen), self.canContinueSessionHandshake else { throw CancellationError() }
            return text
        }
        let connecting = ContinuousClock.now
        await transition(from: .capsLoaded)
        guard isCurrent(gen), canContinueSessionHandshake else { return }

        // Create the WS session (opened wait budget = caps handshake, sent down by the server, with the starter as fallback)
        let client: any SpeechSessionClient
        do {
            client = try await preparation.route.start(request, handshakeTimeout: caps.timeouts.handshake, context: context)
        } catch {
            logHandler("speech session start failed: \(SpeechFailure.logLabel(for: error))", .error)
            guard isCurrent(gen), session != nil else { return }
            await transition(from: .sessionStartFailed(error))
            return
        }
        guard isCurrent(gen), canContinueSessionHandshake else {
            await client.close()
            return
        }
        self.preparation = nil
        // opened (including sessionId) was already consumed by the starter's event loop while it waited for the handshake, and this session's event loop
        // cannot see it — read the session id from the client. The session id goes into the unified log: a release incident can query the server directly by log
        // (CloudWatch/Loki search by sessionId).
        let openedID = await client.serverSessionID()
        guard isCurrent(gen), canContinueSessionHandshake else {
            await client.close()
            return
        }
        serverSessionID = openedID
        // Flush context.asr as early as possible: AX lines already parsed during the handshake are sent up immediately (early extraction, early
        // injection); AX empty + OCR already landed during the handshake takes the fallback.
        // Later results are delivered by finishAXContextCapture / finishScreenLineCapture.
        deliverASRContext(client: client)
        let ms = Self.elapsedMilliseconds(_:)
        logHandler(
            "speech session opened sessionId=\(serverSessionID ?? "-") audioReadyMs=\(ms(pressed.duration(to: audioReady))) connectAtMs=\(ms(pressed.duration(to: connecting))) openedMs=\(ms(pressed.duration(to: .now)))"
            + " context=\(preparation.reason) waitMs=\(preparation.waitMs) contextChars=\(preparation.contextChars) hotWords=\(request.hotWords.count) smartCleanup=\(request.smartCleanup)",
            .notice
        )

        // sessionStarted: on the normal path commit recording and start the audio pump; if the handshake phase already asked to end,
        //    the Board path keeps the already-published finalizing, other inputs keep the existing recording → finalizing,
        //    and both drain the capture stream first, then finalize to the server.
        await transition(from: .sessionStarted(client: client, endRequestedBeforeReady: endRequestedBeforeReady))
        guard isCurrent(gen), session != nil else { return }

        // Late resend of visual lines: OCR that completed during the handshake and was not yet delivered is sent up via context.polish
        // (accepted before server-side polish starts; the key-up deadline is decided by overlayStop, with deliver guarding once more internally).
        deliverScreenLines(client: client)

        // maxSession is started only while still in recording; sessionStarted(flag true) has already entered
        // finalizing, where finalize has cancelled the latch/maxSession and started settle.
        if session?.state == .recording {
            startMaxSessionWatchdog(caps: caps)
        }

        for await event in client.events {
            guard isCurrent(gen), session != nil, !Task.isCancelled else { return }
            switch event {
            case .opened(let sessionID):
                // On the production path opened was already consumed by the starter (see runSession comment); this branch serves
                // test doubles (events sent straight into this loop) and potential multi-path implementations.
                if let sessionID { serverSessionID = sessionID }
            case .partial(let text):
                if session?.state == .recording { commit(preview: text) }
            case .speechStarted, .utteranceEnded:
                break
            case .final(let text, let secondPass):
                lastSecondPass = secondPass
                await transition(from: .serverFinal(text: text))
            case .polishDone(let polished, let changed, let status, let errorCode):
                await transition(from: .serverPolishDone(polished: polished, changed: changed, status: status, errorCode: errorCode))
            case .error(let code, let message, let fatal):
                await transition(from: .serverError(code: code, message: message, fatal: fatal))
                if session?.state == .failed || !isCurrent(gen) { return }
            case .closed:
                await transition(from: .serverClosed)
                return
            }
        }

        // Stream ended without closed → transport failure (a cancel triggered by teardown does not count)
        guard isCurrent(gen), !Task.isCancelled, session != nil else { return }
        await transition(from: .serverStreamEnded)
    }

    /// The upload never reads the microphone directly. A rejected chunk invalidates the whole
    /// transcription, while the independent recorder continues to take the rest of the sentence.
    private func startUpload(_ buffer: DictationAudioBuffer, client: any SpeechSessionClient) {
        let gen = generation
        transmission = SpeechTransmission {
            try await buffer.send(to: client)
        } onFailure: { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.logHandler("audio upload interrupted", .warning)
            await self.markConnectionFailure(.connectionFailed)
        }
    }

    private func drainAndFinalize(client: any SpeechSessionClient) async {
        let gen = generation
        guard let upload = transmission else { return }
        await captureLine.stopIfNotEnded()
        guard isCurrent(gen), await upload.succeeded(), isCurrent(gen),
              session?.state == .finalizing else { return }
        await finalize(client: client)
    }

    // MARK: - Finalization

    /// Unified commit point for entering finalizing: commit the state and arm the settle watchdog and dead-link probe.
    /// Draining the buffer, sending finalize and waiting for finalization all happen in the finalizing state; the watchdog bounds the whole span from entry
    /// (capture-settlement.md "Timeout budget"), not depending on any single await returning.
    private func enterFinalizing() {
        latchTimerTask?.cancel()
        latchTimerTask = nil
        maxSessionTask?.cancel()
        maxSessionTask = nil
        session?.state = .finalizing
        commit()
        startSettleWatchdog()
        startLinkProbe()
    }

    /// Finalize-frame send budget: a single-frame send on an established connection completes in milliseconds on a healthy path;
    /// exceeding the budget counts as a dead link. Client hard abort (capture-settlement.md "Timeout budget") —
    /// URLSessionWebSocketTask's send is not bound by the URLSession timeout, so a budget must be set explicitly.
    private static let finalizeSendBudget: Duration = .seconds(5)

    private func finalize(client: any SpeechSessionClient) async {
        let gen = generation
        if let lastPCM = captureLine.buffer?.lastSentAt {
            let delay = Self.elapsedMilliseconds(lastPCM.duration(to: .now))
            logHandler("voice finalize lastPCMToFinalizeMs=\(delay)", .debug)
        }
        finalizeRequested = true
        let send = SpeechTransmission {
            try await client.finalize()
        } onFailure: { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            await self.fail(.connectionFailed)
        }
        transmission = send
        let budget = Task { [weak self, sleepClock] in
            try? await sleepClock.sleep(for: Self.finalizeSendBudget)
            guard !Task.isCancelled, let self, self.isCurrent(gen),
                  self.session?.state == .finalizing, !self.finalizeFrameSent else { return }
            await self.fail(.connectionFailed)
        }
        defer { budget.cancel() }
        guard await send.succeeded(), isCurrent(gen), session?.state == .finalizing else { return }
        finalizeFrameSent = true
    }

    private func completeSession(gen: Int) async {
        guard isCurrent(gen), let session else { return }
        let duration = Date().timeIntervalSince(session.startedAt)
        // Very-short discard uses the recording duration (capture start → stop intent): the settlement wall clock includes handshake and finalization waits,
        // and comparing it to the threshold would make the `<500ms` branch never hold in production. teardown clears the capture line,
        // so the decision and completion share the value taken here.
        let recordingDuration = captureLine.recordedDuration
        let decisionDuration = recordingDuration ?? duration
        let result = makeResult()

        // Recognition has finished. Its deadlines must not race the external paste.
        finalizeFrameSent = true
        settleTask?.cancel()
        linkProbeTask?.cancel()
        transmission?.cancel()
        let decision = await VoiceCompletionDecider(
            minimumRecordingDuration: minimumRecordingDuration,
            transcriptPublisher: transcriptPublisher,
            delivery: delivery
        ).complete(recordingDuration: .seconds(decisionDuration), result: result)

        guard isCurrent(gen), !Task.isCancelled else { return }
        settling = true
        generation += 1
        let kind: VoiceSessionCompletion.Kind
        let message: UserFacingMessage?
        switch decision {
        case .discardTooShort:
            kind = .discardedTooShort
            message = nil
            logHandler("voice session discarded (too short) recordedDuration=\(String(format: "%.3f", decisionDuration))s", .debug)
        case .discardEmpty:
            kind = .discardedEmpty
            message = Self.userMessage(key: "voice.error.noAudioInput")
        case .deliverToTutorial:
            guard let result else { preconditionFailure("Practice preview requires a transcript result") }
            kind = .tutorialPreview(result: result)
            message = nil
        case .deliverToScreen:
            guard let result else { preconditionFailure("Screen Other delivery requires a transcript result") }
            kind = .deliveredToScreen(result: result)
            logHandler("voice session delivered to screen chars=\(result.original.count)", .notice)
            message = nil
        case .deliver(_, .clipboardWriteFailed):
            kind = .failed(failure: .internalError)
            message = Self.userMessage(key: "voice.error.clipboardWriteFailed")
        case .deliver(let text, let outcome):
            guard let result else { preconditionFailure("Focused delivery requires a transcript result") }
            kind = .delivered(result: result, outcome: outcome)
            let polishFailed = result.polishStatus == .failed
            message = switch (outcome, polishFailed) {
            case (.pasted, true): Self.userMessage(key: "voice.outcome.pastedPolishFailed")
            case (.pasted, false): Self.userMessage(key: "voice.outcome.pasted")
            case (.copiedToClipboard, true): Self.userMessage(key: "voice.outcome.copiedPolishFailed")
            case (.copiedToClipboard, false): Self.userMessage(key: "voice.outcome.copied")
            case (.clipboardWriteFailed, _): preconditionFailure("Failed delivery cannot be successful")
            }
            logHandler("voice session delivered chars=\(text.count) outcome=\(outcome) polishFailed=\(polishFailed)", .notice)
        }

        let audio: DictationAudioFile?
        if decision == .discardTooShort {
            await captureLine.discardAudio()
            audio = nil
        } else {
            audio = await captureLine.finishAudio(retention: .full)
        }
        let completion = VoiceSessionCompletion(
            kind: kind,
            startedAt: session.startedAt,
            sessionDuration: duration,
            recordingDuration: recordingDuration,
            audio: audio,
            audioDuration: captureLine.audioDuration(of: audio),
            serverSessionID: serverSessionID,
            secondPass: lastSecondPass,
            sourceContext: recordSourceContext
        )
        await teardown()
        commitIdle(userMessage: message)
        delegate?.captureRunnerDidComplete(completion)
    }

    private func fail(
        _ failure: SpeechFailure,
        recognitionInterrupted: Bool = false,
        captureInterrupted: Bool = false
    ) async {
        guard !settling, let session, session.state != .failed else { return }
        settling = true
        generation += 1
        let gen = generation
        self.session?.state = .failed
        let duration = Date().timeIntervalSince(session.startedAt)
        logHandler("voice session failed sessionId=\(serverSessionID ?? "-") failure=\(failure.diagnosticName)", .error)

        // Freeze network work before draining the microphone. A blocked send cannot hold the file open.
        sessionTask?.cancel()
        transmission?.cancel()
        captureLine.buffer?.stopUpload()
        await captureLine.drainRecording()
        let emptyCapture = activeClient != nil && captureLine.isEmptyCapture
        let failedAudio = await captureLine.finishAudio(
            retention: emptyCapture && !recognitionInterrupted ? .headerShellOnly : .full
        )
        let recordingDuration = captureLine.recordedDuration
        let hasAudio = failedAudio.map { file in
            let bytes = file.byteCount - DictationAudioFile.wavHeaderByteCount
            guard bytes > 0 else { return false }
            guard captureLine.buffer?.totalBytes == bytes else {
                logHandler("recorded byte count differs from capture", .error)
                return false
            }
            return true
        } ?? false
        await teardown()

        // History can take longer than the next key press. Its result belongs only to this notice.
        settling = false
        let recordingSaved = await delegate?.captureRunnerDidCompleteFailure(
            VoiceSessionCompletion(
                kind: recognitionInterrupted
                    ? .recognitionInterrupted(partial: makeResult())
                    : .failed(failure: failure),
                startedAt: session.startedAt,
                sessionDuration: duration,
                recordingDuration: recordingDuration,
                audio: failedAudio,
                audioDuration: captureLine.audioDuration(of: failedAudio),
                serverSessionID: serverSessionID,
                secondPass: lastSecondPass,
                sourceContext: recordSourceContext
            )
        ) ?? false
        guard isCurrent(gen), self.session?.state == .failed else { return }
        let userMessage = failureMessage(for: failure,
            recordingSaved: recordingSaved && hasAudio, captureInterrupted: captureInterrupted)
        commit(userMessage: userMessage)

        // Transient failures auto-return to idle: failures that need user action (empty-capture microphone prompt, not signed in, recognition language unavailable) stay for 2.8s
        // to leave enough reading time, the rest keep 1.4s; pressing again/cancelling in the meantime can start over directly.
        let needsUserAction = (recognitionInterrupted && !hasAudio) || failure == .loginRequired || failure.isLanguageUnsupported
            || ((emptyCapture || failure.isNoSpeechVerdict)
                && failure != .permissionDenied && userMessage.key != "voice.error.requiresLogin")
        let recoveryDelay = needsUserAction ? Duration.seconds(2.8) : failureRecoveryDelay
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            try? await self.sleepClock.sleep(for: recoveryDelay)
            guard !Task.isCancelled,
                  self.generation == gen,
                  self.session?.state == .failed
            else { return }
            await self.transition(from: .recoveryTimeout)
        }
    }

    private func makeResult() -> VoiceTranscriptResult? {
        let original = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return nil }
        let polished = polishedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? original
        return VoiceTranscriptResult(
            original: original,
            polished: polished,
            polishChanged: polishChanged,
            polishStatus: polishStatus
        )
    }

    // MARK: - Timeout watchdog

    private func startMaxSessionWatchdog(caps: SpeechCapabilities) {
        maxSessionTask?.cancel()
        let deadline = caps.timeouts.maxSession - caps.timeouts.finalizeSettle
        guard deadline > .zero else {
            // Server spec abnormal: give up the client's proactive finalization; the server's maxSession hard limit is the fallback
            return
        }
        maxSessionTask = Task { [weak self, sleepClock, generation] in
            try? await sleepClock.sleep(for: deadline)
            guard let self, !Task.isCancelled, self.isCurrent(generation) else { return }
            await self.transition(from: .maxSessionDeadline)
        }
    }

    /// settle margin: this side's timer starts earlier than the server closes the window (finalize in flight), plus the transport time of
    /// the closed frame being sent down. The two caps parameters (finalizeSettle + polish) are server-side budgets, see
    /// docs/modules/VoiceInput/capture-settlement.md "Timeout budget".
    private static let settleWatchdogMargin: Duration = .seconds(5)

    /// Whole-finalizing budget, armed on entering finalizing: covers pump draining, finalize sending
    /// and waiting for server finalization. Budget = the sum of the server's finalizeSettle + polish finalization windows:
    /// the polish tail of a healthy session can exceed a single finalizeSettle window, and timing by it alone would kill slow but healthy sessions early.
    private func startSettleWatchdog() {
        settleTask?.cancel()
        // Default fallback aligned with the server config.go defaults (only used in the window where caps are not loaded).
        let finalizeSettle = currentTimeouts?.finalizeSettle ?? .seconds(8)
        let polish = currentTimeouts?.polish ?? .seconds(12)
        settleTask = Task { [weak self, sleepClock, generation] in
            try? await sleepClock.sleep(for: finalizeSettle + polish + Self.settleWatchdogMargin)
            guard let self, !Task.isCancelled, self.isCurrent(generation),
                  self.session?.state == .finalizing else { return }
            await self.transition(from: .settleTimeout)
        }
    }

    // MARK: - Dead-link probe (hint signal)

    private static let linkProbeInterval: Duration = .seconds(1)
    /// Number of consecutive unsatisfied confirmations: absorbs the momentary path jitter of a network switch (Wi-Fi↔wired),
    /// detection to settlement takes about 2-3s.
    private static let linkProbeConfirmations = 2

    /// Poll the network path during finalizing: NWPath unsatisfied only says the local egress path is gone
    /// (it cannot see an upstream black hole), so it is only a hint to speed up settlement and the timeout budgets remain the fallback.
    /// notReady passes (a false kill costs more than a miss, same criterion as the class A precheck); no probing in the recording phase,
    /// keeping the class B silent semantics (capture-settlement.md "Failure classification").
    private func startLinkProbe() {
        guard let source = networkInterfaceStatus else { return }
        linkProbeTask?.cancel()
        linkProbeTask = Task { [weak self, generation] in
            var consecutiveUnsatisfied = 0
            while let self, !Task.isCancelled {
                try? await self.sleepClock.sleep(for: Self.linkProbeInterval)
                guard !Task.isCancelled else { return }
                guard let status = try? await source.currentStatus() else { continue }
                guard !Task.isCancelled, self.isCurrent(generation),
                      self.session?.state == .finalizing else { return }
                if status == .unsatisfied {
                    consecutiveUnsatisfied += 1
                    if consecutiveUnsatisfied >= Self.linkProbeConfirmations {
                        await self.transition(from: .linkUnsatisfied)
                        return
                    }
                } else {
                    consecutiveUnsatisfied = 0
                }
            }
        }
    }

    private func transitionLinkUnsatisfied() async {
        guard session?.state == .finalizing else { return }
        confirmedLocalNetworkUnavailable = true
        await fail(.networkUnavailable)
    }

    // MARK: - Cleanup

    private func teardown() async {
        preparation?.cancel()
        preparation = nil
        sessionTask?.cancel()
        transmission?.cancel()
        drainTask?.cancel()
        axContextTask?.cancel()
        latchTimerTask?.cancel()
        maxSessionTask?.cancel()
        settleTask?.cancel()
        linkProbeTask?.cancel()
        screenLineTask?.cancel()
        sessionTask = nil
        transmission = nil
        drainTask = nil
        axContextTask = nil
        latchTimerTask = nil
        maxSessionTask = nil
        settleTask = nil
        linkProbeTask = nil
        screenLineTask = nil

        await captureLine.reset()
        if let client = activeClient {
            activeClient = nil
            // Best effort. A stuck transport belongs to this attempt and cannot block local settlement.
            Task { await client.close() }
        }
        await transcriptTargetCapturer?.clearCapturedTarget()
    }

    // MARK: - Snapshot commit

    private func commit(preview: String? = nil) {
        guard let session else { return }
        delegate?.captureRunnerDidPublish(
            VoiceSessionSnapshot(state: session.state, pushToTalkMode: session.pushToTalkMode, preview: preview)
        )
    }

    private func commit(state: VoiceSessionState) {
        session?.state = state
        commit()
    }

    private func commit(userMessage: UserFacingMessage) {
        guard let session else { return }
        delegate?.captureRunnerDidPublish(
            VoiceSessionSnapshot(state: session.state, pushToTalkMode: session.pushToTalkMode, userMessage: userMessage)
        )
    }

    private func commitIdle(userMessage: UserFacingMessage?) {
        settling = false
        session = nil
        delegate?.captureRunnerDidPublish(
            VoiceSessionSnapshot(state: .idle, pushToTalkMode: nil, userMessage: userMessage)
        )
    }

    // MARK: - Transition sub-actions

    private func transitionSessionStarted(client: any SpeechSessionClient, endRequestedBeforeReady: Bool) async {
        guard canContinueSessionHandshake else { return }
        guard let buffer = captureLine.buffer else {
            await fail(.internalError)
            return
        }

        activeClient = client
        startUpload(buffer, client: client)
        if endRequestedBeforeReady {
            // The tutorial path keeps the capture and the connecting state before the handshake completes, and briefly passes through recording once ready
            // before finalizing (the observable state sequence matches the tutorial's delayed mic stop). On the other paths finalizing was already entered at stop,
            // and it must not bounce back to recording just to start the send pump.
            if session?.state == .connecting {
                commit(state: .recording)
                enterFinalizing()
            }
            self.endRequestedBeforeReady = false
            // Release the session's event loop so a close during this drain cannot be mistaken
            // for a response to the finalize frame sent later.
            drainTask = Task { [weak self, generation] in
                guard let self, self.isCurrent(generation), !Task.isCancelled else { return }
                await self.drainAndFinalize(client: client)
            }
        } else {
            commit(state: .recording)
        }
    }

    private var canContinueSessionHandshake: Bool {
        guard let session else { return false }
        return session.state == .connecting ||
            (session.state == .finalizing && endRequestedBeforeReady)
    }

    private func transitionLatchTimerFired() {
        guard let session,
              Self.usesTapHoldSemantics(session.source),
              session.pushToTalkMode == nil,
              session.state == .preparing || session.state == .connecting || session.state == .recording
        else { return }
        self.session?.pushToTalkMode = .hold
        commit()
    }

    private func transitionAudioPumpEnded() async {
        await fail(.internalError, captureInterrupted: true)
    }

    private func transitionServerFinal(_ text: String) {
        guard let session, session.state == .recording || session.state == .finalizing else { return }
        finalText = finalText.isEmpty ? text : finalText + " " + text
    }

    private func transitionServerPolishDone(_ polished: String, changed: Bool, status: VoicePolishStatus, errorCode: String?) {
        guard let session, session.state == .recording || session.state == .finalizing else { return }
        polishedText = polished
        polishChanged = changed
        polishStatus = status
        polishErrorCode = errorCode
        // A polish failure is a degraded delivery the user does not notice: leave an error-level trace (visible in release) carrying sessionId +
        // the server errorCode, so this one entry locates the server-side polish:failed incident across both ends.
        if status == .failed {
            logHandler(
                "polish failed sessionId=\(serverSessionID ?? "-") errorCode=\(errorCode ?? "-")",
                .error
            )
        }
        // Server polish truth trace: the trace summary records only metering (status / accepted candidate count / line count), not original text;
        // trace absent = release build (contextTrace not requested) or the server did not send it back.
        var summary = "server polish done status=\(status.rawValue) changed=\(changed)"
        if let errorCode {
            summary += " errorCode=\(errorCode)"
        }
        logHandler(summary, .debug)
    }

    private func transitionServerError(code: String, message: String, fatal: Bool) async {
        guard let session else { return }
        let failure = mapServerFailure(code: code, message: message)
        if fatal {
            // noSpeech: the server has proven there is no speech in progress, so stop the mic and settle immediately;
            // finalizing: the user has already stopped, there is nothing to protect, so settle immediately without pointless waiting;
            // other fatals during recording are class B — only mark; recording continues and stays quiet meanwhile.
            if failure.isNoSpeechVerdict || session.state == .finalizing {
                await fail(failure)
            } else {
                await markConnectionFailure(failure)
            }
            return
        }
        // non-fatal hints (WS_AUDIO_IDLE etc.) are shown only in recording; ignored in finalizing.
        // Server hint signals also go to the log (warning), so they do not appear only in the UI with no trace in the log stream.
        logHandler("server hint code=\(code)", .warning)
        if code == "WS_AUDIO_IDLE", session.state == .recording {
            commit(userMessage: Self.userMessage(key: "voice.hint.audioIdle"))
        }
    }

    private func transitionServerClosed() async {
        guard let session else { return }
        switch session.state {
        case .finalizing:
            // A close before the last audio write has completed is an interruption, even after key-up.
            if finalizeRequested {
                await completeSession(gen: generation)
            } else {
                await fail(.connectionFailed, recognitionInterrupted: true)
            }
        case .recording:
            // closed only marks: no interruption or prompt while speech is in progress (quiet meanwhile); when the user stops, settle with the
            // recognition-interrupted outcome — no text pasted; the first-half text and the full recording are filed
            recognitionInterruptedMark = true
            transmission?.cancel()
            captureLine.buffer?.stopUpload()
            logHandler("server closed during recording; marked recognition-interrupted sessionId=\(serverSessionID ?? "-")", .warning)
        default:
            break
        }
    }

    private func transitionServerStreamEnded() async {
        guard let session, session.state == .recording || session.state == .finalizing else { return }
        if session.state == .recording {
            await markConnectionFailure(.connectionFailed)
        } else {
            await fail(.connectionFailed)
        }
    }

    /// Class B marker: only recorded, does not interrupt recording, stays quiet (no prompt); when the user has already stopped (finalizing)
    /// no longer delay, settle by the marker immediately. When a recognition-interrupted marker already exists the outcome goes to it first.
    private func markConnectionFailure(_ failure: SpeechFailure) async {
        if pendingConnectionFailure == nil { pendingConnectionFailure = failure }
        transmission?.cancel()
        captureLine.buffer?.stopUpload()
        logHandler("connection failure marked (deferred settlement) failure=\(failure.diagnosticName)", .warning)
        guard recognitionInterruptedMark == false,
              session?.state == .finalizing || endRequestedBeforeReady
        else { return }
        await fail(pendingConnectionFailure ?? failure)
    }

    private func transitionSettleTimeout() async {
        guard session?.state == .finalizing else { return }
        // Attribution split in two: finalize frame not delivered = drain/send stuck on a dead link → connection failure;
        // delivered but no finalization arrives = server finalization lost (typical symptom of final/polishDone lost) → recognition timeout.
        await fail(finalizeFrameSent ? .finalizeTimeout : .connectionFailed)
    }

    private func transitionRecoveryTimeout() {
        guard let session, session.state == .failed else { return }
        self.session = nil
        commitIdle(userMessage: nil)
    }

    // MARK: - Session parameters and error mapping

    private func mapCapabilitiesFailure(_ error: Error) -> SpeechFailure {
        if let capsError = error as? SpeechCapabilitiesError {
            switch capsError {
            case .server(let code, let message):
                return .server(code: code, message: message)
            case .invalidResponse:
                return .internalError
            }
        }
        // Auth domain error: the AuthTokenSource boundary should throw AuthTokenError;
        // the runner is unaware of storage or transport implementations such as UserDefaults / Keychain / HTTP.
        if let authError = error as? AuthTokenError {
            return mapAuthTokenFailure(authError)
        }
        return mapTransportFailure(error)
    }

    private func mapStartFailure(_ error: Error) -> SpeechFailure {
        if let startError = error as? SpeechSessionStartError {
            switch startError {
            case .server(let code, let message):
                return .server(code: code, message: message)
            case .connectionFailed, .handshakeTimeout, .connectionLost, .closedBeforeOpened:
                return .connectionFailed
            case .internalError:
                return .internalError
            }
        }
        if let authError = error as? AuthTokenError {
            return mapAuthTokenFailure(authError)
        }
        return mapTransportFailure(error)
    }

    private func mapServerFailure(code: String, message: String) -> SpeechFailure {
        .server(code: code, message: message)
    }

    private func mapTransportFailure(_ error: Error) -> SpeechFailure {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                confirmedLocalNetworkUnavailable = true
                return .networkUnavailable
            case .networkConnectionLost, .dataNotAllowed:
                return .networkUnavailable
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .timedOut:
                return .connectionFailed
            default:
                return .connectionFailed
            }
        }
        return .internalError
    }

    private func mapAuthTokenFailure(_ error: AuthTokenError) -> SpeechFailure {
        switch error {
        case .notAuthenticated:
            return .server(code: "AUTH_UNAUTHORIZED", message: "login required")
        case .sessionInvalidated(let code):
            return .server(code: code, message: code)
        case .refreshFailed:
            return .internalError
        }
    }

    // MARK: - Copy mapping

    private static func usesTapHoldSemantics(_ source: PhysicalControlSourceKind) -> Bool {
        source == .screen
    }

    private func failureMessage(
        for failure: SpeechFailure,
        recordingSaved: Bool,
        captureInterrupted: Bool = false
    ) -> UserFacingMessage {
        if failure == .permissionDenied { return Self.userMessage(key: "microphonePermissionRequired") }
        if failure == .credentialsUnavailable { return Self.userMessage(key: "voice.error.credentialsUnavailable") }
        if failure == .loginRequired { return Self.userMessage(key: "voice.error.signInOrConnectSpeech") }
        if failure.isLanguageUnsupported { return Self.userMessage(key: "voice.error.languageUnsupported") }
        // The codes that end the session on a refresh: one shared set, so the notice covers every one of them.
        if case .server(let code, _) = failure, AuthTokenError.sessionInvalidatingCodes.contains(code) {
            return Self.userMessage(key: "voice.error.requiresLogin")
        }
        if failure.isQuotaExhausted { return Self.userMessage(key: "voice.error.quotaExhausted") }
        if case .server(let code, _) = failure, let message = Self.speechPluginMessage(code: code, recordingSaved: recordingSaved) {
            return message
        }
        if captureInterrupted {
            return recordingSaved ? Self.userMessage(key: "voice.error.deviceDisconnectedSaved")
                : Self.userMessage(key: "voice.error.deviceDisconnected")
        }
        if failure == .networkUnavailable, confirmedLocalNetworkUnavailable {
            return recordingSaved ? Self.userMessage(key: "voice.error.networkUnavailableSaved")
                : Self.userMessage(key: "voice.error.networkUnavailable")
        }
        if failure.isNoSpeechVerdict { return Self.userMessage(key: "voice.error.noAudioInput") }
        return recordingSaved ? Self.userMessage(key: "voice.error.recordingSaved")
            : Self.userMessage(key: "voice.error.internal")
    }

    /// Errors on the speech-plugin path: point to the one thing the user can fix (selection, configuration, key, network, quota, the plugin itself).
    private static func speechPluginMessage(code: String, recordingSaved: Bool) -> UserFacingMessage? {
        switch code {
        case SpeechPluginErrorCode.notConfigured:
            return userMessage(key: "voice.error.customNotConfigured")
        case SpeechPluginErrorCode.apiKeyUnreadable:
            return userMessage(key: "voice.error.customKeyUnreadable")
        case SpeechPluginErrorCode.networkUnavailable:
            return recordingSaved ? userMessage(key: "voice.error.networkUnavailableSaved")
                : userMessage(key: "voice.error.networkUnavailable")
        case SpeechPluginErrorCode.unreachable:
            return recordingSaved ? userMessage(key: "voice.error.customUnreachableSaved")
                : userMessage(key: "voice.error.customUnreachable")
        case SpeechPluginErrorCode.unauthorized:
            return userMessage(key: "voice.error.customUnauthorized")
        case SpeechPluginErrorCode.quotaExceeded:
            return userMessage(key: "voice.error.customQuotaExceeded")
        case SpeechPluginErrorCode.commandUnavailable:
            return userMessage(key: "voice.error.customCommandUnavailable")
        case SpeechPluginErrorCode.pluginUnavailable:
            return userMessage(key: "voice.error.customPluginUnavailable")
        case SpeechPluginErrorCode.commandFailed:
            return recordingSaved ? userMessage(key: "voice.error.customCommandFailedSaved")
                : userMessage(key: "voice.error.customCommandFailed")
        default:
            return nil
        }
    }

    private static func userMessage(key: String) -> UserFacingMessage {
        UserFacingMessage(key: key)
    }

    private func isCurrent(_ gen: Int) -> Bool {
        gen == generation
    }
}
