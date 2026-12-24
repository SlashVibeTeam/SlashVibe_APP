import Combine
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Coordinates the active Screen endpoint. Task actions must match an applied display transaction.
@MainActor
public final class ScreenCoordinator: ObservableObject {
    // Connection observers must not receive a new event for every board refresh.
    @Published public private(set) var connectionState: ScreenConnectionState = .disconnected
    @Published public private(set) var displayState = DisplayState()

    private var storedLastSentAt: Date?
    private var storedLastAppliedSequence: UInt64?
    private var lastPublishedContent: DisplaySnapshot?
    // Do not use @Published: navigation state is subscribed to separately, so changing pages does not trigger a whole-page SwiftUI refresh of views observing this coordinator.
    private var storedNavigationState: DisplayNavigationState? {
        didSet { if oldValue != storedNavigationState { navigationSubject.send(storedNavigationState) } }
    }
    private let navigationSubject = CurrentValueSubject<DisplayNavigationState?, Never>(nil)

    public var lastSnapshot: DisplaySnapshot? { displayState.snapshot }
    public var lastSentAt: Date? { storedLastSentAt }
    /// Snapshot sequence number most recently committed by the device. It may lag behind the latest local rebuild, which is still in flight.
    public var lastAppliedSequence: UInt64? { storedLastAppliedSequence }
    public var navigationState: DisplayNavigationState? { storedNavigationState }
    /// Page and detail task reported by the device, for the simulated device mirror to follow; returns to nil on disconnect or device change.
    public var navigationStates: AnyPublisher<DisplayNavigationState?, Never> {
        navigationSubject.eraseToAnyPublisher()
    }

    private let voiceCoordinator: any DisplayVoiceStateSource
    private let taskObservation: (any AgentMonitorSnapshotSource)?
    private let responsePort: (any AgentMonitorResponsePort)?
    private let transport: any ScreenRuntimeTransport
    private let projectionPublisher: any DisplayProjectionPort
    private let endpointStore: DeviceEndpointStore
    private let inputs: ScreenInputPipeline
    /// One consumer across suspend/resume. Unavailable until the first input-capable grant.
    public var inputAvailability: AsyncStream<Bool> { inputs.binding.inputAvailability }
    private let deviceVoice: ScreenVoiceInputCoordinator?
    private let voiceTargetResolver: VoiceTargetResolver
    private var hostScroll: HostConversationScrollCoordinator?
    private let hostSessionHandoff: HostSessionHandoffCoordinator
    private let questionWorkflow: ScreenQuestionWorkflow
    private let screenOtherDictation: ScreenOtherDictationCoordinator
    private let projector: any DisplayProjector
    private let tokenMetricsObservation: (any TokenMetricsStreamSource)?
    private let quotaDiagnostic: @Sendable (String, [String: String]) -> Void
    /// Read each time the list is rebuilt; after a change in Settings, `sessionOrderingDidChange()` triggers a rebuild.
    private let sessionOrdering: @Sendable () -> AgentSessionOrdering
    private let snapshotScheduler: DisplaySnapshotScheduler

    private var cancellables: Set<AnyCancellable> = []
    private var inboundTask: Task<Void, Never>?
    private var commitTask: Task<Void, Never>?
    private var taskObservationTask: Task<Void, Never>?
    private var elapsedTimeTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var tokenMetricsTask: Task<Void, Never>?
    private var hasStarted = false
    private var presentationSession = UUID()
    private var sequence: UInt64 = 0
    private var consecutiveTransportFailures = 0
    private var preferredPage: DisplayPage = .glance
    private var selectedTokenProvider: AgentProvider?
    private var lastObservedVoiceState: DisplayVoiceActivity = .idle
    private var tokenMetricsSnapshot = TokenMetricsSnapshot()
    private var agentMonitorSnapshot = AgentMonitorSnapshot()
    private var readyCompletionAfter: Date = .distantFuture
    /// Session list ordering memory (freshness, effective activity, device-read, debounce); in memory only.
    private var orderingMemory = SessionListOrderingMemory()
    /// The most recent operation on the device (key, joystick, page change); within 5 seconds it counts as browsing and the list does not reorder for now.
    private var lastDeviceInputAt: Date?
    private var orderingWakeTask: Task<Void, Never>?
    private static let browsingQuietPeriod: TimeInterval = 5
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private var screenEndpointPolicy: DeviceEndpointPolicy

    public init(
        voiceCoordinator: any DisplayVoiceStateSource,
        taskObservation: (any AgentMonitorSnapshotSource)? = nil,
        responsePort: (any AgentMonitorResponsePort)? = nil,
        transport: any ScreenRuntimeTransport,
        projectionPublisher: any DisplayProjectionPort,
        endpointStore: DeviceEndpointStore,
        physicalControlEventHandler: @escaping @MainActor (PhysicalControlEventKind) -> Void = { _ in },
        voiceInputHandler: (@MainActor (PhysicalControlEventKind, VoiceTarget, USBInputReport.OtherCandidate?) -> Void)? = nil,
        screenOtherDictation: (any ScreenOtherDictationPort)? = nil,
        voiceRoutingPolicy: VoiceRoutingPolicy = .presentedDetail,
        newConversationChordHandler: (@MainActor (Bool) -> Void)? = nil,
        undoCurrentInputHandler: @escaping @MainActor () -> Void = {},
        deviceVoice: ScreenVoiceInputCoordinator? = nil,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void = { _, _ in },
        projector: any DisplayProjector = DefaultDisplayProjector(),
        tokenMetricsObservation: (any TokenMetricsStreamSource)? = nil,
        sleepClock: any SleepClock = ContinuousSleepClock(),
        snapshotRebuildDebounceDuration: Duration = .milliseconds(120),
        snapshotRebuildMinimumInterval: TimeInterval = 0.5,
        externalAppFocus: (any HostApplicationFocusPort)? = nil,
        jumpPort: (any JumpAnchorExecutionPort)? = nil,
        hostScrollPort: (any HostConversationScrollPort)? = nil,
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil,
        quotaDiagnostic: @escaping @Sendable (String, [String: String]) -> Void = { _, _ in },
        sessionOrdering: @escaping @Sendable () -> AgentSessionOrdering = { .default },
        keymap: (@Sendable () -> Keymap)? = nil,
        frontmostApplication: @escaping @Sendable () -> String? = { nil },
        keymapActionHandler: @escaping @MainActor (KeymapAction) -> Void = { _ in },
        keymapClock: any SleepClock = ContinuousSleepClock()
    ) {
        self.sessionOrdering = sessionOrdering
        self.voiceCoordinator = voiceCoordinator
        self.deviceVoice = deviceVoice
        self.taskObservation = taskObservation
        self.responsePort = responsePort
        self.transport = transport
        self.projectionPublisher = projectionPublisher
        self.endpointStore = endpointStore
        let questionWorkflow = ScreenQuestionWorkflow()
        self.questionWorkflow = questionWorkflow
        let voiceTargetResolver = VoiceTargetResolver(policy: voiceRoutingPolicy)
        self.voiceTargetResolver = voiceTargetResolver
        self.screenEndpointPolicy = DeviceEndpointPolicy(
            registry: endpointStore.endpointRegistry,
            expectedBindingGeneration: nil
        )
        self.projector = projector
        self.tokenMetricsObservation = tokenMetricsObservation
        self.quotaDiagnostic = quotaDiagnostic
        self.snapshotScheduler = DisplaySnapshotScheduler(
            sleepClock: sleepClock,
            rebuildDebounceDuration: snapshotRebuildDebounceDuration,
            rebuildMinimumInterval: snapshotRebuildMinimumInterval,
            logHandler: logHandler
        )
        let resolvedLogHandler = logHandler ?? { _, _ in }
        self.logHandler = resolvedLogHandler
        let inputBinding = ScreenInputBinding()
        weak var handoffScroll: HostConversationScrollCoordinator?
        let hostSessionHandoff = HostSessionHandoffCoordinator(
            externalAppFocus: externalAppFocus,
            jumpPort: jumpPort,
            log: resolvedLogHandler,
            onVoiceBlockChanged: { inputBinding.setBlockedTask($0) },
            onJumpCompleted: { handoffScroll?.calibrateAfterHandoff(for: $0) },
            onOpenSettled: { action, generation, taken in
                transport.reportOutcome(action, taken ? .succeeded : .failed,
                                        bindingGeneration: generation, log: resolvedLogHandler)
            }
        )
        self.hostSessionHandoff = hostSessionHandoff
        self.screenOtherDictation = ScreenOtherDictationCoordinator(
            voicePort: screenOtherDictation, transport: transport, questionWorkflow: questionWorkflow,
            hostSessionHandoff: hostSessionHandoff, logHandler: resolvedLogHandler)
        self.inputs = ScreenInputPipeline(
            binding: inputBinding, deviceVoice: deviceVoice, txBatteryHandler: txBatteryHandler,
            keymap: keymap, frontmost: frontmostApplication, clock: keymapClock,
            handle: { kind, input in
                // Inline Other is validated against the published question and never pastes into the previous app.
                let inlineOther = input?.otherCandidate != nil && voiceInputHandler != nil
                if kind == .pushToTalkPressed, !inlineOther,
                   hostSessionHandoff.shouldBlockVoiceStart(
                       taskID: input?.target?.taskID, activity: voiceCoordinator.voiceActivity
                   ) {
                    resolvedLogHandler("Device voice capture rejected: host session handoff is not ready", .warning)
                    return
                }
                if let voiceInputHandler {
                    if kind == .pushToTalkPressed, let candidate = input?.otherCandidate {
                        guard let target = input?.target,
                              questionWorkflow.bindings.shows(
                                  taskID: target.taskID, snapshotNumber: target.snapshotNumber),
                              questionWorkflow.bindings.otherTarget(for: candidate)?.taskID == target.taskID else {
                            resolvedLogHandler("rejected Screen Other press: task or board changed", .warning)
                            return
                        }
                    }
                    let handoff = input?.target.flatMap { hostSessionHandoff.voiceInputTarget(for: $0.taskID) }
                    voiceInputHandler(
                        kind, voiceTargetResolver.resolve(input, handoffTarget: handoff), input?.otherCandidate)
                } else {
                    physicalControlEventHandler(kind)
                }
            }, chord: newConversationChordHandler, undo: undoCurrentInputHandler, perform: keymapActionHandler)
        if let hostScrollPort {
            let handoff = self.hostSessionHandoff
            self.hostScroll = HostConversationScrollCoordinator(
                port: hostScrollPort,
                canScroll: { [weak self] taskID in
                    guard let self else { return false }
                    return handoff.scrollAnchor(taskID: taskID, requireCompleted: true) != nil
                        && (handoff.controlsWaitingScroll(taskID: taskID)
                            || !self.questionWorkflow.bindings.hasSelectableWaitingOptions(forTaskID: taskID))
                },
                log: resolvedLogHandler
            )
            handoffScroll = self.hostScroll
        }

    }

    deinit {
        inboundTask?.cancel()
        commitTask?.cancel()
        taskObservationTask?.cancel()
        elapsedTimeTask?.cancel()
        connectionTask?.cancel()
        tokenMetricsTask?.cancel()
    }

    public func start() {
        logHandler("start requested hasStarted=\(hasStarted)", .info)
        guard !hasStarted else { return }
        hasStarted = true

        bindInputs()

        if let taskObservation {
            taskObservationTask = Task { [weak self] in
                let snapshots = await taskObservation.makeSnapshotStream()
                for await snapshot in snapshots {
                    guard let self, !Task.isCancelled else { return }
                    self.agentMonitorSnapshot = snapshot
                    if let timing = snapshot.livenessTiming { self.logHandler(timing.displayLogLine(), .debug) }
                    self.questionWorkflow.reconcile(with: snapshot)
                    self.scheduleSnapshotRebuild(reason: "agent-monitor", forceSend: false)
                }
            }
        }

        let session = UUID()
        presentationSession = session
        connectionTask = Task { @VoiceCaptureActor [weak self, inputs, transport, endpointStore] in
            await transport.start()
            for await state in transport.connectionStates {
                guard let self, !Task.isCancelled else { return }
                inputs.receiveConnection(state, store: endpointStore, screen: self, session: session)
            }
        }

        let observations = transport.inboundEvents
        inboundTask = Task { @VoiceCaptureActor [weak self, inputs] in
            for await observation in observations {
                guard let self, !Task.isCancelled else { return }
                inputs.receive(observation, screen: self, session: session)
            }
        }

        // A publisher may vend a single stream for its whole lifetime. Keep one reader
        // across preview/normal handoff and reject receipts while routing is stopped.
        if commitTask == nil {
            let commits = projectionPublisher.commits
            commitTask = Task { [weak self] in
                for await commit in commits {
                    guard let self else { return }
                    if self.hasStarted { self.handleProjectionCommit(commit) }
                }
            }
        }

        if let tokenMetricsObservation {
            tokenMetricsTask = Task { [weak self] in
                let snapshots = await tokenMetricsObservation.makeTokenMetricsStream()
                for await snapshot in snapshots {
                    guard let self, !Task.isCancelled else { return }
                    self.tokenMetricsSnapshot = snapshot
                    self.scheduleSnapshotRebuild(reason: "token-metrics", forceSend: false)
                }
            }
        }

        elapsedTimeTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self else { return }
                guard self.connectionState.phase == .ready,
                      self.agentMonitorSnapshot.presences.values.contains(where: {
                          if case .working? = $0.currentMainTurn?.state { return true }
                          return false
                      }) else { continue }
                self.scheduleSnapshotRebuild(reason: "elapsed-time", forceSend: false)
            }
        }

        rebuildSnapshot(reason: "startup", forceSend: true)
    }

    public func stop() async {
        guard hasStarted else { return }
        hasStarted = false
        connectionTask?.cancel()
        inboundTask?.cancel()
        inputs.binding.revoke()
        // The next activation cannot accept input on a cached binding before its first connection report.
        screenEndpointPolicy = DeviceEndpointPolicy(registry: endpointStore.endpointRegistry, expectedBindingGeneration: nil)
        connectionState = .disconnected
        storedLastAppliedSequence = nil
        lastPublishedContent = nil
        questionWorkflow.reset()
        readyCompletionAfter = .distantFuture
        orderingWakeTask?.cancel()
        orderingWakeTask = nil
        voiceTargetResolver.reset()
        storedNavigationState = nil
        screenOtherDictation.reset()
        deviceVoice?.reset()
        hostScroll?.resetSession()
        hostSessionHandoff.reset()

        let tasks = [
            inboundTask,
            taskObservationTask,
            elapsedTimeTask,
            connectionTask,
            tokenMetricsTask,
        ].compactMap { $0 } + snapshotScheduler.cancel()
        tasks.forEach { $0.cancel() }
        inboundTask = nil
        taskObservationTask = nil
        elapsedTimeTask = nil
        connectionTask = nil
        tokenMetricsTask = nil
        cancellables.removeAll()

        await inputs.reset(interrupt: true)
        await transport.stop()
        for task in tasks {
            await task.value
        }
    }

    public var tutorial: DeviceTutorialCoordinator? {
        didSet { inputs.binding.setTutorial(tutorial != nil) }
    }
    private var tutorialBoard: TaskBoardSnapshot?
    private var tutorialBoardAck = TutorialBoardAcknowledgement()

    /// Forward tutorial input diagnostics, dropping it when the generation does not match (the transport callback comes from an old binding).
    /// The caller only handles the thread hop; the source of truth for the generation check is maintained here.
    public func applyTutorialInputDiagnostics(
        _ input: ScreenDebugInputDiagnostics,
        transportBindingGeneration generation: EndpointBindingGeneration
    ) {
        guard connectionState.bindingGeneration == generation else { return }
        if let tutorial, input.submitted != lastLoggedTutorialInputCount {
            lastLoggedTutorialInputCount = input.submitted
            logHandler("tutorial input diagnostics step=\(tutorial.snapshot.step) ready=\(tutorial.snapshot.ready) inputReady=\(input.ready) submitted=\(input.submitted) last=\(input.lastSubmitted) resets=\(input.resets) boardAcknowledged=\(tutorialBoardAcknowledged) applied=\(storedLastAppliedSequence ?? 0) minimum=\(tutorialBoardAck.minimumSequence)", .info)
        }
        tutorial?.inputDiagnostics(input)
    }
    private var lastLoggedTutorialInputCount: UInt32?

    @discardableResult
    public func applyTutorialJoystickDirection(
        _ direction: PhysicalControlEventKind?,
        transportBindingGeneration generation: EndpointBindingGeneration,
        sourceChanged: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard screenEndpointPolicy.isReady,
              connectionState.bindingGeneration == generation,
              tutorialBoardAcknowledged, let tutorial else { return false }
        let previousCount = tutorial.snapshot.scrollCount
        let accepted = tutorial.joystickDirection(direction, sourceChanged: sourceChanged, now: now)
        if tutorial.snapshot.scrollCount != previousCount {
            logHandler("tutorial raw joystick direction=\(direction?.rawValue ?? "center") scrollCount=\(tutorial.snapshot.scrollCount) step=\(tutorial.snapshot.step)", .info)
        }
        return accepted
    }

    public var tutorialBoardAcknowledged: Bool {
        screenEndpointPolicy.isReady && tutorialBoard != nil && tutorialBoardAck.isAcknowledged
    }
    /// An available input route, not a claim that a separate wireless controller is online.
    public var tutorialInputAvailable: Bool {
        screenEndpointPolicy.isReady && connectionState.deviceInfo?.supportsInputReturn == true
    }
    public func setTutorialBoard(_ board: TaskBoardSnapshot?) {
        var previous = tutorialBoard
        previous?.generatedAt = board?.generatedAt ?? .distantPast
        let changed = previous != board
        tutorialBoard = board
        logHandler("tutorial board active=\(board != nil)", .info)
        if changed {
            tutorialBoardAck.boardChanged(afterSequence: sequence)
            tutorial?.invalidateDeviceNavigation()
        }
        scheduleSnapshotRebuild(reason: "tutorial", forceSend: true)
    }

    /// Tutorial options retain the same rendered-snapshot validation as live questions.
    static func tutorialInteractionMatches(_ action: ScreenSemanticInteractionAction,
                                           rendered: TaskCardInteractionSnapshot) -> Bool {
        switch action.kind {
        case .submitWaitingOption:
            guard rendered.kind == .waiting, rendered.waitingID == action.waitingID else { return false }
            guard action.choices == nil else { return true }
            return rendered.options.contains { $0.id == action.optionID && $0.kind == action.optionKind }
        case .openHostSession, .returnHostSession:
            return rendered.kind == .hostHandoff
        case .previousQuestion, .skipQuestion:
            // A tutorial question has only one question and no back slot.
            return false
        }
    }

    /// Mac-side physical-control events are first handed to the tutorial: the tutorial decides whether to consume; consumed events and the one that just triggered the tutorial display
    /// go no further, and the rest enter voice routing as usual.
    public func routePhysicalControlEventForTutorial(_ event: PhysicalControlEvent) -> Bool {
        guard let tutorial else { return false }
        let wasStartPage = tutorial.snapshot.step == .collection
        let consumed = tutorial.consume(event)
        logHandler("tutorial input source=\(event.source) kind=\(event.kind) ready=\(tutorial.snapshot.ready) step=\(tutorial.snapshot.step) consumed=\(consumed)", .info)
        return wasStartPage || consumed
    }

    private func bindInputs() {
        voiceCoordinator.voiceActivityPublisher
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                guard let self else { return }
                let forceSend = snapshot != self.lastObservedVoiceState
                self.lastObservedVoiceState = snapshot
                if forceSend {
                    self.scheduleSnapshotRebuild(
                        reason: "overlay-phase",
                        forceSend: true
                    )
                } else {
                    self.scheduleSnapshotRebuild(reason: "overlay-update", forceSend: false)
                }
            }
            .store(in: &cancellables)
    }

    /// The ordering setting changed: rebuild the list with the new strategy, merged into one publish by the snapshot scheduler.
    /// While the device is browsing, the safe refresh point still applies, and existing sessions move only after browsing ends.
    public func sessionOrderingDidChange() {
        guard hasStarted else { return }
        scheduleSnapshotRebuild(reason: "session-ordering", forceSend: false)
    }

    /// An operation on the device (keys, joystick, and page changes are all received here): within 5 seconds the list does not reorder for now, and reorders once after things are still.
    public func noteDeviceInput(now: Date = Date()) {
        lastDeviceInputAt = now
        scheduleOrderingWake(now: now, browsing: true)
    }

    /// Browsing: staying on the detail page, or having had an operation within 5 seconds.
    private func isBrowsingDevice(now: Date) -> Bool {
        if storedNavigationState?.page == .detail { return true }
        guard let lastDeviceInputAt else { return false }
        return now.timeIntervalSince(lastDeviceInputAt) < Self.browsingQuietPeriod
    }

    /// Opening a session's detail on the device counts as having seen it on the device (read state on the computer is not synced to the device).
    private func markDetailViewedOnDevice(_ state: DisplayNavigationState) {
        guard state.page == .detail else { return }
        for presence in agentMonitorSnapshot.presences.values {
            let card = AgentTaskBoardProjection.cardID(for: presence.id)
            if TaskCardInteractionIdentifiers.taskID(for: card) == state.detailTaskID {
                orderingMemory.markViewedOnDevice(cardID: card, at: Date())
                return
            }
        }
    }

    /// Reorder at the due time: browsing has been still for 5 seconds, a read-retention expiry, a debounce expiry, a freshness expiry — take the earliest.
    private func scheduleOrderingWake(now: Date, browsing: Bool) {
        var wake = orderingMemory.nextChange(after: now)
        if browsing, let lastDeviceInputAt {
            let quietEnd = lastDeviceInputAt.addingTimeInterval(Self.browsingQuietPeriod)
            if quietEnd > now { wake = min(wake ?? quietEnd, quietEnd) }
        }
        orderingWakeTask?.cancel()
        guard let wake, hasStarted else { orderingWakeTask = nil; return }
        let delay = max(0.05, wake.timeIntervalSince(now))
        orderingWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled else { return }
            self?.scheduleSnapshotRebuild(reason: "session-order-wake", forceSend: false)
        }
    }

    private func scheduleSnapshotRebuild(reason: String, forceSend: Bool) {
        snapshotScheduler.scheduleRebuild(reason: reason, forceSend: forceSend) { [weak self] reason, force in
            self?.rebuildSnapshot(reason: reason, forceSend: force)
        }
    }

    private func rebuildSnapshot(reason: String, forceSend: Bool) {
        sequence += 1
        let generatedAt = Date()
        let voiceActivity = voiceCoordinator.voiceActivity
        let previousSelection = lastSnapshot?.taskBoard?.selectedCardID
        orderingMemory.observe(agentMonitorSnapshot.presences.values, now: generatedAt)
        let browsing = isBrowsingDevice(now: generatedAt)
        scheduleOrderingWake(now: generatedAt, browsing: browsing)
        var taskBoard = AgentTaskBoardProjection(
            readyCompletionAfter: readyCompletionAfter, ordering: sessionOrdering(),
            memory: orderingMemory, frozen: browsing
        ).makeTaskBoard(
            from: agentMonitorSnapshot,
            selectedCardID: previousSelection,
            previousOrder: lastSnapshot?.taskBoard?.cards.map(\.id) ?? [],
            questionProgressByCardID: questionWorkflow.questionProgressByCardID,
            generatedAt: generatedAt
        )
        if let tutorialBoard { taskBoard = tutorialBoard }
        taskBoard.tokenMetrics = tutorialBoard == nil ? tokenMetricsSnapshot : tutorialBoard?.tokenMetrics
        let projection = projector.project(
            sequence: sequence,
            input: DisplayProjectionInput(
                preferredPage: preferredPage,
                selectedTokenProvider: selectedTokenProvider,
                endpointStatus: screenEndpointPolicy.status,
                taskBoard: taskBoard,
                voiceState: voiceActivity,
                audioLevelWindow: voiceCoordinator.audioLevelWindow
            ),
            generatedAt: generatedAt
        )
        snapshotScheduler.noteRebuilt()
        if projection != displayState {
            displayState = projection
        }

        scheduleSnapshotSend(force: forceSend, reason: reason)
    }

    private func scheduleSnapshotSend(force: Bool, reason: String) {
        snapshotScheduler.scheduleSend(force: force, reason: reason) { [weak self] force, reason in
            guard let self else { return false }
            let targetSequence = lastSnapshot?.sequence
            await sendCurrentSnapshot(force: force, reason: reason)
            return lastSnapshot?.sequence != targetSequence
        }
    }

    private static func contentComparableSnapshot(_ snapshot: DisplaySnapshot) -> DisplaySnapshot {
        var comparable = snapshot
        comparable.sequence = 0
        comparable.generatedAt = .distantPast
        if var metrics = comparable.tokenMetrics {
            metrics.providers = metrics.providers.map { provider in
                var provider = provider
                provider.updatedAt = nil
                return provider
            }
            comparable.tokenMetrics = metrics
        }
        if var waveform = comparable.waveform {
            waveform.levelBars = []
            waveform.peak = 0
            waveform.capturedAt = .distantPast
            comparable.waveform = waveform
        }
        return comparable
    }

    private func sendCurrentSnapshot(force: Bool, reason: String) async {
        // Only snapshots carrying a dashboard are sent to the device; other display modes are left to the in-app screen view.
        guard let snapshot = lastSnapshot, snapshot.taskBoard != nil else { return }
        let endpointPolicy = screenEndpointPolicy
        guard endpointPolicy.isReady,
              let generation = endpointPolicy.expectedBindingGeneration,
              inputs.binding.grant?.policy.permitsDisplay(generation) == true else {
            quotaDiagnostic("screen.gate", ["status": "blocked", "reason": "endpoint_not_ready"])
            return
        }
        quotaDiagnostic("screen.gate", ["status": "ready", "sequence": String(snapshot.sequence)])
        guard screenEndpointPolicy == endpointPolicy else { return }
        let comparable = Self.contentComparableSnapshot(snapshot)
        guard force || comparable != lastPublishedContent else { return }
        await publishSnapshot(snapshot, reason: reason, generation: generation, endpointPolicy: endpointPolicy)
    }

    private func publishSnapshot(
        _ snapshot: DisplaySnapshot,
        reason: String,
        generation: EndpointBindingGeneration,
        endpointPolicy: DeviceEndpointPolicy
    ) async {
        var diagnosticFields = ["sequence": String(snapshot.sequence),
                                "generation": String(describing: generation)]
        for (index, metric) in ((snapshot.taskBoard?.tokenMetrics ?? snapshot.tokenMetrics)?.providers ?? []).prefix(2).enumerated() {
            diagnosticFields["slot_\(index)"] = "\(metric.provider.rawValue):\(metric.billingKind.rawValue)"
            diagnosticFields["primary_\(index)"] = String(metric.expandedPrimaryValue)
            diagnosticFields["secondary_\(index)"] = String(metric.expandedSecondaryValue)
        }
        quotaDiagnostic("screen.send", diagnosticFields)
        let receipt = await projectionPublisher.publish(DisplayProjectionEnvelope(
            target: DeviceEndpointStore.primaryScreenEndpointID,
            bindingGeneration: generation,
            snapshot: snapshot
        ))
        guard screenEndpointPolicy == endpointPolicy else { return }
        diagnosticFields["receipt"] = String(describing: receipt)
        quotaDiagnostic("screen.receipt", diagnosticFields)
        switch receipt {
        case .submitted:
            logHandler(
                "submitted display snapshot reason=\(reason) sequence=\(snapshot.sequence)",
                .debug
            )
        case .unchanged, .superseded:
            break
        // The endpoint has no screen to refresh (a simulated device whose build lacks the firmware rendering library): the link is fine and is not counted as a send failure.
        case .screenUnavailable:
            break
        case .rejected, .unavailable:
            consecutiveTransportFailures += 1
            logHandler(
                "failed to send display snapshot reason=\(reason) receipt=\(String(describing: receipt)) failureCount=\(consecutiveTransportFailures)",
                .error
            )
        }
    }

    /// The device's commit result for a sent snapshot. Content that has been committed counts as shown on the device: it updates the send dedup baseline and registers interaction bindings.
    private func handleProjectionCommit(_ commit: DisplayProjectionCommit) {
        switch commit {
        case .applied(let binding, let snapshotNumber, let snapshot):
            guard screenEndpointPolicy.permitsDisplay(binding), inputs.binding.grant?.policy.permitsDisplay(binding) == true,
                  snapshot.taskBoard != nil else { return }
            storedLastAppliedSequence = snapshot.sequence
            lastPublishedContent = Self.contentComparableSnapshot(snapshot)
            recordPublishedTaskBindings(snapshot, snapshotNumber: snapshotNumber)
            storedLastSentAt = Date()
            consecutiveTransportFailures = 0
            logHandler("device applied display snapshot sequence=\(snapshot.sequence)", .debug)
        case .rejected(let binding, let sequence, let reason):
            guard screenEndpointPolicy.permitsDisplay(binding) else { return }
            consecutiveTransportFailures += 1
            logHandler(
                "device rejected display snapshot sequence=\(sequence) reason=\(reason) failureCount=\(consecutiveTransportFailures)",
                .error
            )
        }
    }

    private func recordPublishedTaskBindings(_ snapshot: DisplaySnapshot, snapshotNumber: UInt64) {
        var voiceTargets: [UInt64: VoiceTarget] = [:]
        let grouped = Dictionary(grouping: snapshot.taskBoard?.cards ?? [], by: { TaskCardInteractionIdentifiers.taskID(for: $0.id) })
        for (taskID, cards) in grouped where cards.count == 1 {
            let matches = agentMonitorSnapshot.presences.values.filter { AgentTaskBoardProjection.cardID(for: $0.id) == cards[0].id }
            guard matches.count == 1, let presence = matches.first else { continue }
            if presence.id.product != .codex {
                voiceTargets[taskID] = .focusedInput
            } else if case .application(.codexThread(let id)) = presence.jumpAnchor {
                voiceTargets[taskID] = .codexConversation(id: id)
            } else {
                voiceTargets[taskID] = .unresolvedDetail
            }
        }
        voiceTargetResolver.record(voiceTargets)

        questionWorkflow.applied(snapshot.taskBoard, snapshotNumber: snapshotNumber)
        if tutorialBoardAck.applied(
            sequence: snapshot.sequence, snapshotNumber: snapshotNumber,
            showsBoard: tutorialBoard != nil && snapshot.taskBoard == tutorialBoard),
           tutorialBoardAcknowledged {
            tutorial?.acknowledgePracticeBoard()
        }
        if questionWorkflow.bindings.interactionsByTaskID.keys.contains(where: {
            questionWorkflow.bindings.hasSelectableWaitingOptions(forTaskID: $0)
                && hostSessionHandoff.scrollAnchor(taskID: $0, requireCompleted: false) != nil
                && !hostSessionHandoff.controlsWaitingScroll(taskID: $0)
        }) {
            hostScroll?.cancel()
        }
    }

    func presentConnection(_ change: ScreenInputBinding.Change, session: UUID) {
        guard hasStarted, session == presentationSession else { return }
        let wasReady = screenEndpointPolicy.isReady
        let previousGeneration = screenEndpointPolicy.expectedBindingGeneration
        let endpointPolicy = change.policy
        let state = change.state
        screenEndpointPolicy = endpointPolicy
        if previousGeneration != endpointPolicy.expectedBindingGeneration || !endpointPolicy.isReady {
            screenOtherDictation.reset()
            tutorialBoardAck.connectionChanged()
            tutorial?.invalidateDeviceNavigation()
            tutorial?.setReady(false)
        }
        if !endpointPolicy.isReady {
            readyCompletionAfter = .distantFuture
        } else if !wasReady || previousGeneration != endpointPolicy.expectedBindingGeneration
                    || readyCompletionAfter == .distantFuture {
            readyCompletionAfter = state.updatedAt
        }
        if previousGeneration != endpointPolicy.expectedBindingGeneration {
            lastPublishedContent = nil
            storedLastAppliedSequence = nil
            voiceTargetResolver.reset()
            storedNavigationState = nil
            questionWorkflow.reset()
            hostScroll?.resetSession()
            hostSessionHandoff.reset()
        }
        if !endpointPolicy.isReady {
            hostScroll?.cancel()
            hostSessionHandoff.reset()
        }
        if state != connectionState { connectionState = state }
        if endpointPolicy.isReady,
           previousGeneration != endpointPolicy.expectedBindingGeneration || !wasReady {
            rebuildSnapshot(reason: "connection-ready", forceSend: true)
        }
        let level: LogLevel = state.phase == .failed ? .error : .debug
        logHandler(
            "transport connection state changed phase=\(state.phase.rawValue) reason=\(state.reason ?? "") transport=\(state.deviceInfo?.transportKind.rawValue ?? "unknown")",
            level
        )
    }

    /// The first joystick direction after input state is invalidated comes from the re-established input source.
    private var inputSourceWasInvalidated = false

    func presentObservation(_ observation: ScreenInboundObservation, session: UUID) {
        guard hasStarted, session == presentationSession else { return }
        // Navigation is an ordinary device observation, admitted through the
        // same binding gate as status and input. Voice policy only consumes it;
        // it must not introduce a second navigation subscriber or state owner.
        guard Self.acceptsInboundObservation(observation, policy: screenEndpointPolicy) else { return }
        switch observation.event {
        case .txBattery:
            preconditionFailure("Battery samples are consumed at device ingress")
        case .navigationState(let state):
            let previous = storedNavigationState
            let pageChanged = previous?.page != state.page || previous?.detailTaskID != state.detailTaskID
            if pageChanged {
                logHandler(
                    "Screen navigation page=\(state.page.name) task=\(state.detailTaskID) "
                        + "snapshot=\(state.viewedSnapshotNumber)",
                    .info
                )
            }
            storedNavigationState = state
            if pageChanged {
                markDetailViewedOnDevice(state)
                noteDeviceInput()
                // The device cancels scrolling on a page change or detail-task change and sends no separate input state; the host session's scrolling stops here.
                hostScroll?.cancel()
            }
            tutorial?.navigation(state)
            _ = hostSessionHandoff.observeNavigation(state)
        case .physicalInput(let input):
            logHandler("Screen physical input kind=\(input.kind.rawValue) seq=\(input.sequence)", .info)
            noteDeviceInput()
        case .joystickDirection(let change):
            noteDeviceInput()
            let input: PhysicalControlEventKind? = switch change.direction {
            case .up: .switchBoardPrevious
            case .down: .switchBoardNext
            case .center, .left, .right: nil
            }
            _ = applyTutorialJoystickDirection(
                input,
                transportBindingGeneration: observation.bindingGeneration,
                sourceChanged: inputSourceWasInvalidated
            )
            inputSourceWasInvalidated = false
        case .hostScroll(let directive):
            if let tutorial {
                if let target = directive.target {
                    logHandler("tutorial host scroll step=\(tutorial.snapshot.step) ready=\(tutorial.snapshot.ready) boardAcknowledged=\(tutorialBoardAcknowledged) task=\(target.taskID) snapshot=\(target.snapshotNumber) minimum=\(String(describing: tutorialBoardAck.minimumSnapshotNumber))", .info)
                    guard tutorialBoardAcknowledged, tutorialBoardAck.showsCurrentBoard(snapshotNumber: target.snapshotNumber),
                          questionWorkflow.bindings.binding(forTaskID: target.taskID)?.kind == .hostHandoff else { return }
                }
                tutorial.hostScroll(directive)
                return // Tutorial scrolling never moves an external application's conversation.
            }
            guard let target = directive.target else {
                hostScroll?.receive(directive, anchor: nil)
                return
            }
            // A task with optional questions has the device scroll the options itself and does not drive the host session.
            if questionWorkflow.bindings.hasSelectableWaitingOptions(forTaskID: target.taskID),
               !hostSessionHandoff.controlsWaitingScroll(taskID: target.taskID) {
                hostScroll?.cancel()
                return
            }
            hostScroll?.receive(directive, anchor: hostSessionHandoff.scrollAnchor(
                taskID: target.taskID, requireCompleted: false
            ))
        case .inputStateInvalidated:
            // Not a user release: a held recording, key gesture, and host scrolling are all wound up as interrupted.
            screenOtherDictation.reset()
            hostScroll?.cancel()
            inputSourceWasInvalidated = true
        case .sourceSwitchRequested:
            // KEY4 is the host's display source switch key, consumed by the screen display service; it is not a screen business input.
            break
        case .semanticInteraction(let action):
            handleSemanticInteraction(action, bindingGeneration: observation.bindingGeneration)
        }
    }

    private func handleSemanticInteraction(
        _ action: ScreenSemanticInteractionAction, bindingGeneration: EndpointBindingGeneration
    ) {
        if action.kind == .returnHostSession {
            if tutorial == nil, hostSessionHandoff.requestReturn(action) { hostScroll?.cancel() }
            return
        }
        if tutorial == nil, action.kind != .openHostSession {
            guard canRespond(on: bindingGeneration) else {
                logHandler("rejected Screen input: no active connection", .warning)
                return
            }
            guard !hostSessionHandoff.controlsWaitingScroll(taskID: action.taskID) else {
                reportRejection(action, "rejected Screen input: Mac is handling the current session",
                                bindingGeneration: bindingGeneration)
                return
            }
            handleQuestion(action, bindingGeneration: bindingGeneration)
            return
        }
        guard let renderedInteraction = questionWorkflow.bindings.binding(for: action) else {
            reportRejection(action, "rejected Screen interaction: no published task binding",
                            bindingGeneration: bindingGeneration)
            return
        }
        if let tutorial {
            guard tutorialBoardAcknowledged, tutorialBoardAck.showsCurrentBoard(snapshotNumber: action.snapshotSequence) else {
                logHandler("tutorial dropped Screen action kind=\(String(describing: action.kind)) snapshot=\(action.snapshotSequence) minimum=\(String(describing: tutorialBoardAck.minimumSnapshotNumber)) acknowledged=\(tutorialBoardAcknowledged)", .info)
                return
            }
            guard Self.tutorialInteractionMatches(action, rendered: renderedInteraction) else { return }
            switch action.kind {
            case .submitWaitingOption:
                guard let selection = Self.selection(from: action, rendered: renderedInteraction),
                      tutorial.answer(selection, taskID: action.taskID, waitingID: action.waitingID) else {
                    reportActionOutcome(action, .failed, bindingGeneration: bindingGeneration)
                    return
                }
            case .openHostSession:
                // Only after the open succeeds does the device hand the joystick to the host; on failure it returns 0.
                reportActionOutcome(
                    action,
                    tutorial.semantic(action) ? .succeeded : .failed,
                    bindingGeneration: bindingGeneration)
            case .previousQuestion, .skipQuestion, .returnHostSession:
                break
            }
            return
        }
        let fromWaiting = renderedInteraction.kind == .waiting || renderedInteraction.kind == .approval
        let permitted = fromWaiting
            ? renderedInteraction.waiting?.metadata?.canOpen == true
                && action.waitingID == renderedInteraction.waitingID
                && !questionWorkflow.hasPendingAnswer(taskID: action.taskID)
            : renderedInteraction.kind == .hostHandoff
                && renderedInteraction.waiting?.metadata?.canOpen != false
                && (action.waitingID == 0 || action.waitingID == renderedInteraction.waitingID)
        guard permitted,
              currentInteraction(forTaskID: action.taskID) == renderedInteraction,
              hostSessionHandoff.canOpen,
              let anchor = AgentTaskBoardProjection.jumpAnchor(
                forTaskID: action.taskID,
                in: agentMonitorSnapshot
              ) else {
            reportRejection(action, "rejected Screen host-session action: no unique current jump anchor",
                            bindingGeneration: bindingGeneration)
            return
        }
        hostScroll?.cancel()
        hostSessionHandoff.open(
            action: action, anchor: anchor, bindingGeneration: bindingGeneration,
            openedFromWaiting: fromWaiting,
            stillCurrent: { [weak self] in
                !fromWaiting || self?.currentInteraction(forTaskID: action.taskID) == renderedInteraction
            })
    }

    private func currentInteraction(forTaskID taskID: UInt64) -> TaskCardInteractionSnapshot? {
        questionWorkflow.currentInteraction(
            forTaskID: taskID,
            snapshot: agentMonitorSnapshot,
            previousOrder: lastSnapshot?.taskBoard?.cards.map(\.id) ?? [])
    }

    private func handleQuestion(
        _ action: ScreenSemanticInteractionAction, bindingGeneration: EndpointBindingGeneration
    ) {
        switch questionWorkflow.handle(action, snapshot: agentMonitorSnapshot, canSubmit: responsePort != nil) {
        case .rejected(let message):
            reportRejection(action, message, bindingGeneration: bindingGeneration)
        case .staleDictationRound(let message):
            logHandler(message, .warning)
            reportActionOutcome(action, .staleDictationRound, bindingGeneration: bindingGeneration)
        case .changed(let reason):
            scheduleSnapshotRebuild(reason: reason, forceSend: true)
        case .submit(let submission):
            guard let responsePort else { preconditionFailure("Screen submission requires a response port") }
            if case .question = submission.value {
                scheduleSnapshotRebuild(reason: "screen-question-submit", forceSend: true)
            }
            Task { [weak self] in
                guard let self else { return }
                guard self.canRespond(on: bindingGeneration),
                      !self.hostSessionHandoff.controlsWaitingScroll(taskID: action.taskID),
                      self.questionWorkflow.canDispatch(submission, snapshot: self.agentMonitorSnapshot) else {
                    self.releaseSubmission(submission, bindingGeneration: bindingGeneration)
                    self.logHandler("dropped Screen response: task, board or connection changed", .warning)
                    return
                }
                do {
                    switch submission.value {
                    case .question(_, let answer): try await responsePort.submit(answer)
                    case .approval(let approval): try await responsePort.submit(approval)
                    }
                    self.logHandler("submitted Screen response", .info)
                } catch {
                    self.releaseSubmission(submission, bindingGeneration: bindingGeneration)
                    self.logHandler("failed to submit Screen response: \(error)", .warning)
                }
            }
        }
    }

    private func canRespond(on generation: EndpointBindingGeneration) -> Bool {
        hasStarted && tutorial == nil && screenEndpointPolicy.permitsDisplay(generation)
            && inputs.binding.grant?.policy.permitsDisplay(generation) == true
    }

    private func releaseSubmission(
        _ submission: ScreenQuestionWorkflow.Submission, bindingGeneration: EndpointBindingGeneration
    ) {
        guard questionWorkflow.releaseSubmission(submission) else { return }
        if hasStarted, case .question = submission.value {
            scheduleSnapshotRebuild(reason: "screen-question-submit-failed", forceSend: true)
        }
        guard canRespond(on: bindingGeneration),
              questionWorkflow.bindings.binding(for: submission.action)?.waitingID == submission.action.waitingID else {
            return
        }
        reportActionOutcome(submission.action, .failed, bindingGeneration: bindingGeneration)
    }

    private func reportRejection(
        _ action: ScreenSemanticInteractionAction,
        _ message: String,
        bindingGeneration: EndpointBindingGeneration?
    ) {
        logHandler(message, .warning)
        reportActionOutcome(action, .failed, bindingGeneration: bindingGeneration)
    }

    /// An action from the device wants a result: a successful answer is presented by the snapshot, and only explicit failures, round invalidation, and open results reply with `0x28`.
    /// Unnumbered actions get no reply.
    private func reportActionOutcome(
        _ action: ScreenSemanticInteractionAction,
        _ outcome: USBUserActionResult.Outcome,
        bindingGeneration: EndpointBindingGeneration?
    ) {
        transport.reportOutcome(action, outcome, bindingGeneration: bindingGeneration, log: logHandler)
    }

    /// Return false only for a repeat press during the active Other capture.
    @discardableResult
    public func beginScreenOtherDictation(_ candidate: USBInputReport.OtherCandidate) -> Bool {
        guard let generation = screenEndpointPolicy.expectedBindingGeneration else {
            logHandler("rejected Screen Other candidate: no current connection", .warning)
            return true
        }
        return screenOtherDictation.begin(candidate, generation: generation) { [weak self] in
            guard let self, self.canRespond(on: generation) else { return nil }
            return self.agentMonitorSnapshot
        }
    }
}
