import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Owns the device session and its questions. Views can skip intermediate
/// projections without delaying monitor intake, replies or device delivery.
public actor ScreenCoordinator {
    public nonisolated let practice: ScreenTutorial
    private let snapshots = AsyncStreamFanout<ScreenSnapshot>(retainsLatest: true)

    public nonisolated var snapshot: ScreenSnapshot {
        guard let value = snapshots.retainedValue else { preconditionFailure("Missing initial Screen state") }
        return value
    }

    public nonisolated func makeSnapshotStream() -> AsyncStream<ScreenSnapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    private func publish(_ update: (inout ScreenSnapshot) -> Void) {
        let previous = snapshot
        var next = previous
        update(&next)
        if next != previous { snapshots.yield(next) }
    }

    private let voiceCoordinator: any DisplayVoiceStateSource
    private let taskObservation: (any AgentMonitorSnapshotSource)?
    private let responsePort: (any AgentMonitorResponsePort)?
    private let transport: any ScreenRuntimeTransport
    private let projectionPublisher: any DisplayProjectionPort
    private let endpointStore: DeviceEndpointStore
    private let inputs: ScreenInputPipeline
    // These commands read the Mac's focus or drive the tutorial and app windows.
    public typealias ControlHandler = @MainActor (PhysicalControlEventKind) -> Void
    public typealias VoiceInputHandler = @MainActor (PhysicalControlEventKind, VoiceTarget) -> Void
    public typealias ChordHandler = @MainActor (Bool) -> Void
    public typealias UndoHandler = @MainActor () -> Void
    public typealias KeymapHandler = @MainActor (KeymapBuiltin) -> Void

    private let physicalControlEventHandler: ControlHandler
    private let voiceInputHandler: VoiceInputHandler?
    private let newConversationChordHandler: ChordHandler?
    private let undoCurrentInputHandler: UndoHandler
    private let keymapBuiltinHandler: KeymapHandler
    /// One consumer across suspend/resume. Unavailable until the first input-capable grant.
    public nonisolated var inputAvailability: AsyncStream<Bool> { inputs.binding.inputAvailability }
    private let deviceVoice: ScreenVoiceInputCoordinator?
    private var connectionID: UUID?
    private let hostSession: ScreenHostSession
    private let questionWorkflow: ScreenQuestionWorkflow
    private let screenOtherDictation: ScreenOtherDictationCoordinator
    private let otherVoice: (any ScreenOtherDictationPort)?
    private let projector: any DisplayProjector
    private let tokenMetricsObservation: (any TokenMetricsStreamSource)?
    private let quotaDiagnostic: @Sendable (String, [String: String]) -> Void
    /// Read each time the list is rebuilt; after a change in Settings, `sessionOrderingDidChange()` triggers a rebuild.
    private let sessionOrdering: @Sendable () -> AgentSessionOrdering
    private let display: ScreenDisplay
    private var displayTask: Task<Void, Never>?
    private var presentationTask: Task<Void, Never>?

    private var voiceTask: Task<Void, Never>?
    private var inboundTask: Task<Void, Never>?
    private var commitTask: Task<Void, Never>?
    private var taskObservationTask: Task<Void, Never>?
    private var elapsedTimeTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var tokenMetricsTask: Task<Void, Never>?
    private var hasStarted = false
    private var previousSequence: UInt64 = 0
    private var tokenMetricsSnapshot = TokenMetricsSnapshot()
    private var agentMonitorSnapshot = AgentMonitorSnapshot()
    private var readyCompletionAfter: Date = .distantFuture
    /// Session list ordering memory (freshness, effective activity, device-read, debounce); in memory only.
    private var orderingMemory = SessionListOrderingMemory()
    private var orderingWakeTask: Task<Void, Never>?
    /// The Mac's displays, which the device's backlight follows. It outlives `stop()`: the monitor reports only changes.
    private var hostDisplayPower: HostDisplayPowerState?
    private let logHandler: @Sendable (String, LogLevel) -> Void
    private var screenEndpointPolicy: DeviceEndpointPolicy

    public init(
        voiceCoordinator: any DisplayVoiceStateSource,
        taskObservation: (any AgentMonitorSnapshotSource)? = nil,
        responsePort: (any AgentMonitorResponsePort)? = nil,
        transport: any ScreenRuntimeTransport,
        projectionPublisher: any DisplayProjectionPort,
        endpointStore: DeviceEndpointStore,
        physicalControlEventHandler: @escaping ControlHandler = { _ in },
        voiceInputHandler: VoiceInputHandler? = nil,
        screenOtherDictation: (any ScreenOtherDictationPort)? = nil,
        voiceRoutingPolicy: VoiceRoutingPolicy = .presentedDetail,
        newConversationChordHandler: ChordHandler? = nil,
        undoCurrentInputHandler: @escaping UndoHandler = {},
        deviceVoice: ScreenVoiceInputCoordinator? = nil,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void = { _, _ in },
        projector: any DisplayProjector = DefaultDisplayProjector(),
        tokenMetricsObservation: (any TokenMetricsStreamSource)? = nil,
        sleepClock: any SleepClock = ContinuousSleepClock(),
        snapshotRebuildDebounceDuration: Duration = .milliseconds(120),
        snapshotRebuildMinimumInterval: TimeInterval = 0.5,
        externalAppFocus: (any HostApplicationFocusPort)? = nil,
        jumpPort: (any JumpAnchorExecutionPort)? = nil,
        hostScrollRouter: HostConversationScrollRouter? = nil,
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil,
        quotaDiagnostic: @escaping @Sendable (String, [String: String]) -> Void = { _, _ in },
        sessionOrdering: @escaping @Sendable () -> AgentSessionOrdering = { .default },
        keymap: (@Sendable () -> Keymap)? = nil,
        frontmostApplication: @escaping @Sendable () -> String? = { nil },
        keymapStepRunner: KeymapStepRunner? = nil,
        keymapBuiltinHandler: @escaping KeymapHandler = { _ in },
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
        snapshots.yield(ScreenSnapshot())
        self.screenEndpointPolicy = DeviceEndpointPolicy(
            registry: endpointStore.endpointRegistry,
            expectedBindingGeneration: nil
        )
        self.projector = projector
        self.tokenMetricsObservation = tokenMetricsObservation
        self.quotaDiagnostic = quotaDiagnostic
        self.display = ScreenDisplay(
            sleepClock: sleepClock,
            rebuildDebounceDuration: snapshotRebuildDebounceDuration,
            rebuildMinimumInterval: snapshotRebuildMinimumInterval,
            logHandler: logHandler
        )
        let resolvedLogHandler = logHandler ?? { _, _ in }
        self.logHandler = resolvedLogHandler
        let inputBinding = ScreenInputBinding(voiceRoutingPolicy: voiceRoutingPolicy)
        self.practice = ScreenTutorial(binding: inputBinding, transport: transport, logHandler: resolvedLogHandler)
        self.hostSession = ScreenHostSession(
            externalAppFocus: externalAppFocus,
            jumpPort: jumpPort,
            scrollRouter: hostScrollRouter,
            log: resolvedLogHandler,
            binding: inputBinding,
            onOpenSettled: { action, generation, taken in
                transport.reportOutcome(action, taken ? .succeeded : .failed,
                                        bindingGeneration: generation, log: resolvedLogHandler)
            }
        )
        self.otherVoice = screenOtherDictation
        self.screenOtherDictation = ScreenOtherDictationCoordinator(
            transport: transport, questionWorkflow: questionWorkflow, logHandler: resolvedLogHandler)
        self.physicalControlEventHandler = physicalControlEventHandler
        self.voiceInputHandler = voiceInputHandler
        self.newConversationChordHandler = newConversationChordHandler
        self.undoCurrentInputHandler = undoCurrentInputHandler
        self.keymapBuiltinHandler = keymapBuiltinHandler
        self.inputs = ScreenInputPipeline(
            host: hostSession, deviceVoice: deviceVoice, txBatteryHandler: txBatteryHandler,
            keymap: keymap, frontmost: frontmostApplication, clock: keymapClock,
            supportsChord: newConversationChordHandler != nil, stepRunner: keymapStepRunner, log: resolvedLogHandler
        )
    }

    deinit {
        inboundTask?.cancel()
        voiceTask?.cancel()
        displayTask?.cancel()
        presentationTask?.cancel()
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

        let requests = startDisplay()

        if let taskObservation {
            taskObservationTask = Task { [weak self] in
                let snapshots = await taskObservation.makeSnapshotStream()
                for await snapshot in snapshots {
                    guard let self, !Task.isCancelled else { return }
                    await self.observe(snapshot)
                }
            }
        }

        connectionTask = Task { @VoiceCaptureActor [weak self, inputs, transport, endpointStore] in
            await transport.start()
            for await state in transport.connectionStates {
                guard let self, !Task.isCancelled else { return }
                await inputs.receiveConnection(state, store: endpointStore, afterSequence: requests.sequence,
                                               screen: self)
            }
        }

        let observations = transport.inboundEvents
        inboundTask = Task { @VoiceCaptureActor [weak self, inputs] in
            for await observation in observations {
                guard let self, !Task.isCancelled else { return }
                await inputs.receive(observation, screen: self, requests: requests)
            }
        }

        // A publisher may vend a single stream for its whole lifetime. Keep one reader
        // across preview/normal handoff and reject receipts while routing is stopped.
        if commitTask == nil {
            let commits = projectionPublisher.commits
            commitTask = Task { @HostConversationActor [weak self, display, hostSession, inputs] in
                for await commit in commits {
                    guard !Task.isCancelled else { return }
                    guard let grant = inputs.binding.grant else { continue }
                    if case .applied(let generation, let number, let snapshot) = commit,
                       grant.permitsDisplay(generation, sequence: snapshot.sequence), let board = snapshot.taskBoard {
                        hostSession.synchronizeConnection(grant)
                        hostSession.applied(board, number: number)
                        await self?.handleProjectionCommit(snapshot, number: number,
                                                           bindings: hostSession.published, grant: grant)
                    }
                    await display.record(commit, binding: inputs.binding)
                }
            }
        }

        if let tokenMetricsObservation {
            tokenMetricsTask = Task { [weak self] in
                let snapshots = await tokenMetricsObservation.makeTokenMetricsStream()
                for await snapshot in snapshots {
                    guard let self, !Task.isCancelled else { return }
                    await self.observe(snapshot)
                }
            }
        }

        elapsedTimeTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                await self?.refreshElapsedTime()
            }
        }

        scheduleSnapshotRebuild(reason: "startup", forceSend: true)
    }

    private func observe(_ next: AgentMonitorSnapshot) {
        guard !Task.isCancelled else { return }
        agentMonitorSnapshot = next
        if let timing = next.livenessTiming { logHandler(timing.displayLogLine(), .debug) }
        questionWorkflow.reconcile(with: next)
        scheduleSnapshotRebuild(reason: "agent-monitor", forceSend: false)
    }

    private func observe(_ next: TokenMetricsSnapshot) {
        guard !Task.isCancelled else { return }
        tokenMetricsSnapshot = next
        scheduleSnapshotRebuild(reason: "token-metrics", forceSend: false)
    }

    private func refreshElapsedTime() {
        guard !Task.isCancelled, screenEndpointPolicy.isReady,
              agentMonitorSnapshot.presences.values.contains(where: {
                  if case .working? = $0.currentMainTurn?.state { return true }
                  return false
              }) else { return }
        scheduleSnapshotRebuild(reason: "elapsed-time", forceSend: false)
    }

    public func stop() async {
        guard hasStarted else { return }
        hasStarted = false
        connectionTask?.cancel()
        inboundTask?.cancel()
        inputs.binding.revoke()
        // The next activation cannot accept input on a cached binding before its first connection report.
        screenEndpointPolicy = DeviceEndpointPolicy(registry: endpointStore.endpointRegistry, expectedBindingGeneration: nil)
        connectionID = nil
        // A resumed monitor replays its own latest value. A previous board
        // cannot acquire a new connection's authority while we wait for it.
        agentMonitorSnapshot = AgentMonitorSnapshot()
        tokenMetricsSnapshot = TokenMetricsSnapshot()
        publish {
            $0.displayState = DisplayState()
            $0.connectionState = .disconnected
            $0.lastAppliedSequence = nil
            $0.navigationState = nil
        }
        questionWorkflow.reset()
        readyCompletionAfter = .distantFuture
        orderingWakeTask?.cancel()
        orderingWakeTask = nil
        screenOtherDictation.reset()
        deviceVoice?.reset()

        previousSequence = inputs.binding.displayRequests?.sequence ?? previousSequence
        inputs.binding.displayRequests = nil
        let tasks = [
            displayTask,
            presentationTask,
            inboundTask,
            voiceTask,
            taskObservationTask,
            elapsedTimeTask,
            connectionTask,
            tokenMetricsTask,
        ].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        displayTask = nil
        presentationTask = nil
        inboundTask = nil
        taskObservationTask = nil
        elapsedTimeTask = nil
        connectionTask = nil
        tokenMetricsTask = nil
        voiceTask = nil

        await hostSession.reset()
        let sends = await display.cancel()
        await inputs.reset(interrupt: true)
        await transport.stop()
        for task in tasks + sends {
            await task.value
        }
    }

    @MainActor
    public func setTutorialBoard(_ board: TaskBoardSnapshot?) {
        practice.setTutorialBoard(board)
        // Read the current board when handling the refresh. Queued refreshes
        // cannot put a previous practice step back on the device.
        requestPracticeRefresh()
    }

    private nonisolated func requestPracticeRefresh() {
        Task { await self.scheduleSnapshotRebuild(reason: "tutorial", forceSend: true) }
    }

    /// The ordering setting changed: rebuild the list with the new strategy, merged into one publish by the snapshot scheduler.
    /// While the device is browsing, the safe refresh point still applies, and existing sessions move only after browsing ends.
    public func sessionOrderingDidChange() {
        guard hasStarted else { return }
        scheduleSnapshotRebuild(reason: "session-ordering", forceSend: false)
    }

    /// The device blanks with the Mac's displays and stays on its page without reporting navigation; only a known
    /// `.asleep` does that. Waking shows the open detail again, so a hold that needs it open starts over.
    public func setHostDisplayPower(_ state: HostDisplayPowerState) {
        let woke = hostDisplayPower == .asleep && state == .awake
        hostDisplayPower = state
        guard woke else { return }
        orderingMemory.forgetOpenDetailReplies()
        holdReplyWaitAppliedToOpenDetail()
    }

    private func noteDeviceInput(now: Date = Date()) {
        orderingMemory.noteDeviceInput(at: now)
        scheduleOrderingWake(now: now)
    }

    /// A reply wait is seen after READY's hold. One on the snapshot its detail was opened on needs no more, also once the
    /// user has left; one applied to a detail already open counts only while that detail stays open and lit. The ordering
    /// wake brings the rebuild that finds it. The monitor owns that record, and reporting a wait again before its next
    /// snapshot changes nothing.
    private func reportReplyWaitsSeenOnDevice(now: Date) {
        guard let responsePort else { return }
        for requestID in orderingMemory.replyWaitsViewedOnDevice(
            agentMonitorSnapshot.presences.values, openCardID: sessionOnOpenDetail?.card, now: now) {
            Task { await responsePort.resolveSeenReplyWait(requestID) }
        }
    }

    /// Opening a session's detail on the device counts as having seen it on the device. Read state on the computer does not
    /// move ERROR or READY; only a reply wait is ended by it, at its source.
    private func markDetailViewedOnDevice(_ state: DisplayNavigationState) {
        guard state.page == .detail, let session = monitoredSession(taskID: state.detailTaskID) else { return }
        let bindings = questionWorkflow.bindings
        let opened = AgentTaskBoardProjection.replyWait(in: session.presence, shownBy: bindings.binding(for: state))
        let added = opened == nil
            ? AgentTaskBoardProjection.replyWait(in: session.presence, shownBy: bindings.latestBinding(for: state)) : nil
        orderingMemory.markViewedOnDevice(cardID: session.card, at: Date(), replyWait: opened ?? added,
                                          requiresOpenDetail: added != nil)
    }

    /// The device applied a snapshot under its open detail. A reply wait first shown there starts its hold now; no
    /// navigation report follows to start it. A detail that no longer shows the reply, another request covering it, drops
    /// that hold, so the reply shown again starts a new one.
    private func holdReplyWaitAppliedToOpenDetail() {
        guard let session = sessionOnOpenDetail else { return }
        let shown = questionWorkflow.bindings.binding(forTaskID: TaskCardInteractionIdentifiers.taskID(for: session.card))
        guard let reply = AgentTaskBoardProjection.replyWait(in: session.presence, shownBy: shown) else {
            orderingMemory.forgetOpenDetailReplies()
            return
        }
        guard orderingMemory.heldReplyWait(cardID: session.card) != reply else { return }
        let now = Date()
        orderingMemory.markViewedOnDevice(cardID: session.card, at: now, replyWait: reply, requiresOpenDetail: true)
        scheduleOrderingWake(now: now)
    }

    /// The session whose detail the device is showing now: none on the tutorial's board or a blanked device.
    private var sessionOnOpenDetail: (presence: AgentPresence, card: String)? {
        guard hostDisplayPower != .asleep, inputs.binding.grant?.tutorial == false,
              let state = snapshot.navigationState, state.page == .detail else { return nil }
        return monitoredSession(taskID: state.detailTaskID)
    }

    private func monitoredSession(taskID: UInt64) -> (presence: AgentPresence, card: String)? {
        for presence in agentMonitorSnapshot.presences.values {
            let card = AgentTaskBoardProjection.cardID(for: presence.id)
            if TaskCardInteractionIdentifiers.taskID(for: card) == taskID { return (presence, card) }
        }
        return nil
    }

    private func scheduleOrderingWake(now: Date) {
        orderingWakeTask?.cancel()
        guard hasStarted, let wake = orderingMemory.nextChange(after: now) else {
            orderingWakeTask = nil
            return
        }
        let delay = max(0.05, wake.timeIntervalSince(now))
        orderingWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled else { return }
            await self?.scheduleSnapshotRebuild(reason: "session-order-wake", forceSend: false)
        }
    }

    private func startDisplay() -> ScreenDisplayRequests {
        let requests = ScreenDisplayRequests(after: previousSequence)
        let frames = AsyncStream.makeStream(of: DisplayState.self, bufferingPolicy: .bufferingNewest(1))
        inputs.binding.displayRequests = requests
        voiceTask = requests.followVoice(voiceCoordinator)
        let output = ScreenDisplay.Output(
            binding: inputs.binding, publisher: projectionPublisher, projector: projector,
            voice: voiceCoordinator, diagnostic: quotaDiagnostic, presentation: frames.continuation
        )
        displayTask = Task { [display, stream = requests.stream] in
            await display.run(stream, output: output)
        }
        presentationTask = Task { [weak self, stream = frames.stream] in
            for await frame in stream {
                guard let self, !Task.isCancelled else { return }
                await self.present(frame)
            }
        }
        return requests
    }

    private func present(_ frame: DisplayState) {
        guard !Task.isCancelled else { return }
        publish { $0.displayState = frame }
    }

    private func scheduleSnapshotRebuild(reason: String, forceSend: Bool) {
        guard !Task.isCancelled, let displayRequests = inputs.binding.displayRequests,
              connectionID == inputs.binding.grant?.connectionID else { return }
        if let input = inputs.binding.takeLastDeviceInput() { orderingMemory.noteDeviceInput(at: input) }
        let now = Date()
        orderingMemory.observe(agentMonitorSnapshot.presences.values, now: now)
        reportReplyWaitsSeenOnDevice(now: now)
        let browsing = orderingMemory.isBrowsing(detailVisible: snapshot.navigationState?.page == .detail, now: now)
        scheduleOrderingWake(now: now)
        displayRequests.submit(reason: reason, force: forceSend, content: .init(
            policy: screenEndpointPolicy,
            projection: .init(readyCompletionAfter: readyCompletionAfter, ordering: sessionOrdering(),
                              memory: orderingMemory, frozen: browsing),
            snapshot: agentMonitorSnapshot, questions: questionWorkflow.questionProgressByCardID,
            tutorial: inputs.binding.tutorialBoard, metrics: tokenMetricsSnapshot
        ))
    }

    /// Only the device's applied transaction identifies the options the user can select.
    private func handleProjectionCommit(_ snapshot: DisplaySnapshot, number: UInt64,
                                        bindings: PublishedInteractionBindings, grant: ScreenInputBinding.Grant) {
        guard hasStarted, connectionID == grant.connectionID,
              inputs.binding.grant?.connectionID == grant.connectionID else { return }
        logHandler("device applied display snapshot sequence=\(snapshot.sequence)", .debug)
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
        inputs.binding.recordVoiceTargets(voiceTargets, for: grant)
        questionWorkflow.bindings = bindings
        holdReplyWaitAppliedToOpenDetail()
        if grant.tutorial {
            inputs.enqueue(on: self) { screen in
                guard let active = screen.inputs.binding.grant, active.tutorial,
                      active.connectionID == grant.connectionID else { return }
                screen.practice.applied(snapshot, number: number, bindings: bindings)
            }
        }
        publish { $0.lastAppliedSequence = snapshot.sequence }
    }

    func receiveConnection(_ change: ScreenInputBinding.Change, grant: ScreenInputBinding.Grant) {
        guard hasStarted, inputs.binding.grant?.connectionID == grant.connectionID else { return }
        connectionID = grant.connectionID
        let endpointPolicy = change.policy
        let state = change.state
        screenEndpointPolicy = endpointPolicy
        if change.replacingGrant {
            readyCompletionAfter = endpointPolicy.isReady ? state.updatedAt : .distantFuture
            questionWorkflow.reset()
            screenOtherDictation.reset()
            if grant.tutorial {
                inputs.enqueue(on: self) { screen in
                    guard screen.inputs.binding.grant?.connectionID == grant.connectionID else { return }
                    screen.practice.reset()
                }
            }
        }
        publish {
            $0.connectionState = state
            if change.replacingGrant {
                $0.lastAppliedSequence = nil
                $0.navigationState = nil
            }
        }
        if change.replacingGrant {
            // Invalidate retained ready content before another same-generation
            // recovery. Voice refreshes inherit the last submitted policy.
            scheduleSnapshotRebuild(reason: "connection-changed", forceSend: endpointPolicy.isReady)
        }
        let level: LogLevel = state.phase == .failed ? .error : .debug
        logHandler(
            "transport connection state changed phase=\(state.phase.rawValue) reason=\(state.reason ?? "") transport=\(state.deviceInfo?.transportKind.rawValue ?? "unknown")",
            level
        )
    }

    /// Only contextual Mac commands and the practice UI run here. Commands
    /// that affect a live Screen question are handled directly by the actor.
    @MainActor
    func presentInput(_ intent: ScreenInputPipeline.Intent) {
        switch intent {
        case .chord(let pressed): newConversationChordHandler?(pressed)
        case .undo: undoCurrentInputHandler()
        case .builtin(let action): keymapBuiltinHandler(action)
        case .control(let kind, let input, let requiresIdle):
            guard !requiresIdle || deviceVoice?.activeCaptureID == nil else { return }
            guard input?.otherCandidate == nil || kind != .pushToTalkPressed else { return }
            if kind == .pushToTalkPressed,
               inputs.binding.handoff.shouldBlockVoiceStart(
                   taskID: input?.target?.taskID, activity: voiceCoordinator.voiceActivity
               ) {
                logHandler("Device voice capture rejected: host session handoff is not ready", .warning)
                return
            }
            if let voiceInputHandler {
                voiceInputHandler(kind, inputs.binding.voiceTarget(for: input))
            } else {
                physicalControlEventHandler(kind)
            }
        }
    }

    func receive(_ observation: ScreenInboundObservation, grant: ScreenInputBinding.Grant) {
        guard hasStarted, connectionID == grant.connectionID,
              let active = inputs.binding.grant, active.connectionID == grant.connectionID,
              active.tutorial == grant.tutorial else { return }
        switch observation.event {
        case .navigationState(let state):
            let previous = snapshot.navigationState
            if previous?.page != state.page || previous?.detailTaskID != state.detailTaskID {
                // The Agent Monitor E2E runner observes the device page through this log.
                logHandler(
                    "Screen navigation page=\(state.page.name) task=\(state.detailTaskID) "
                        + "snapshot=\(state.viewedSnapshotNumber)",
                    .info
                )
                if !grant.tutorial { markDetailViewedOnDevice(state) }
                noteDeviceInput()
            }
            publish { $0.navigationState = state }
        case .inputStateInvalidated:
            screenOtherDictation.reset()
        case .semanticInteraction(let action) where !grant.tutorial:
            let generation = observation.bindingGeneration
            guard canRespond(on: generation) else {
                logHandler("rejected Screen input: no active connection", .warning)
                return
            }
            guard !inputs.binding.handoff.controlsWaitingScroll(taskID: action.taskID) else {
                reportRejection(action, "rejected Screen input: Mac is handling the current session",
                                bindingGeneration: generation)
                return
            }
            handleQuestion(action, bindingGeneration: generation)
        default: break
        }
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
            if case .question = submission.value {
                scheduleSnapshotRebuild(reason: "screen-question-submit", forceSend: true)
            }
            let connection = connectionID
            Task { [weak self] in
                await self?.submit(submission, bindingGeneration: bindingGeneration, connection: connection)
            }
        }
    }

    private func submit(_ submission: ScreenQuestionWorkflow.Submission,
                        bindingGeneration: EndpointBindingGeneration, connection: UUID?) async {
        guard let responsePort else { preconditionFailure("Screen submission requires a response port") }
        guard inputs.binding.grant?.connectionID == connection,
              canRespond(on: bindingGeneration),
              !inputs.binding.handoff.controlsWaitingScroll(taskID: submission.action.taskID),
              questionWorkflow.canDispatch(submission, snapshot: agentMonitorSnapshot) else {
            releaseSubmission(submission, bindingGeneration: bindingGeneration, connection: connection)
            logHandler("dropped Screen response: task, board or connection changed", .warning)
            return
        }
        do {
            switch submission.value {
            case .question(_, let answer):
                try await responsePort.submit(answer)
                logHandler("submitted Screen question response", .info)
            case .approval(let approval):
                try await responsePort.submit(approval)
                logHandler("submitted Screen approval response", .info)
            }
        } catch {
            releaseSubmission(submission, bindingGeneration: bindingGeneration, connection: connection)
            logHandler("failed to submit Screen response: \(error)", .warning)
        }
    }

    private func canRespond(on generation: EndpointBindingGeneration) -> Bool {
        guard hasStarted, let grant = inputs.binding.grant, !grant.tutorial,
              grant.connectionID == connectionID else { return false }
        return screenEndpointPolicy.permitsDisplay(generation) && grant.policy.permitsDisplay(generation)
    }

    private func releaseSubmission(
        _ submission: ScreenQuestionWorkflow.Submission, bindingGeneration: EndpointBindingGeneration, connection: UUID?
    ) {
        guard questionWorkflow.releaseSubmission(submission) else { return }
        if hasStarted, case .question = submission.value {
            scheduleSnapshotRebuild(reason: "screen-question-submit-failed", forceSend: true)
        }
        guard inputs.binding.grant?.connectionID == connection, canRespond(on: bindingGeneration),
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

    func admitOther(_ input: ScreenInputEvent, grant: ScreenInputBinding.Grant,
                    press: ScreenVoiceInputCoordinator.Press? = nil,
                    previous: ScreenVoiceInputCoordinator.Press? = nil) {
        guard connectionID == grant.connectionID, !grant.tutorial, inputs.binding.grant?.id == grant.id,
              let candidate = input.otherCandidate, questionWorkflow.bindings.shows(candidate, on: input.target) else {
            logHandler("rejected Screen Other press: task or board changed", .warning)
            return
        }
        if let press {
            press.admitOther(after: previous, while: { inputs.binding.grant?.id == grant.id }) {
                beginScreenOtherDictation(candidate)
            }
        } else {
            beginScreenOtherDictation(candidate)
        }
    }

    @discardableResult
    func beginScreenOtherDictation(_ candidate: USBInputReport.OtherCandidate) -> UUID? {
        guard let generation = screenEndpointPolicy.expectedBindingGeneration else {
            logHandler("rejected Screen Other candidate: no current connection", .warning)
            return nil
        }
        guard let otherVoice else {
            logHandler("rejected Screen Other candidate: voice input unavailable", .warning)
            return nil
        }
        let gesture = inputs.binding.grant?.id
        return screenOtherDictation.begin(candidate, generation: generation, current: {
            otherSnapshot(task: $0, generation: generation)
        }) { id in
            try otherVoice.beginScreenOtherDictation { [weak self] completion in
                // One terminal result per round. The question owner rechecks its identity
                // and connection after the handoff, even if another round has already opened.
                Task { [weak self] in
                    await self?.completeOtherDictation(id, completion: completion, generation: generation,
                                                       gesture: gesture)
                }
            }
        }
    }

    private func completeOtherDictation(
        _ id: UUID, completion: VoiceSessionCompletion, generation: EndpointBindingGeneration, gesture: UUID?
    ) {
        guard inputs.binding.grant?.id == gesture else { return }
        screenOtherDictation.complete(id, completion: completion) {
            otherSnapshot(task: $0, generation: generation)
        }
    }

    private func otherSnapshot(task: UInt64, generation: EndpointBindingGeneration) -> AgentMonitorSnapshot? {
        guard canRespond(on: generation), !inputs.binding.handoff.controlsWaitingScroll(taskID: task) else { return nil }
        return agentMonitorSnapshot
    }
}
