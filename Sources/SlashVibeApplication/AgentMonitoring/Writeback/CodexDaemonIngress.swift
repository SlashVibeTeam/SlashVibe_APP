import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Shared terminals expose pending native approvals and accept replies to questions in their running turn.
public actor CodexDaemonIngress {
    private let port: any CodexIPCApprovalPort
    private let routeRuntime: AgentWritebackCoordinator
    private weak var coordinator: AgentMonitorCoordinator?
    private var tasks: [Task<Void, Never>] = []
    private var active = false
    private var isStopped = false
    private var generation = 0
    private var operations = 0
    private var followed: Set<String> = []
    private var questions: Set<UserInputID> = []
    private var native: [String: [CodexIPCPendingApproval]] = [:]
    private var known: [String: Set<UserInputID>] = [:]
    private var published: [UserInputID: ApprovalRequestObservation] = [:]
    private enum Event {
        case presence(AgentMonitorSnapshot)
        case native(CodexIPCApprovalEvent)
    }
    private var queued: [Event] = []
    private var processing = false

    public init(port: any CodexIPCApprovalPort, routeRuntime: AgentWritebackCoordinator) {
        self.port = port
        self.routeRuntime = routeRuntime
    }

    public func attach(_ coordinator: AgentMonitorCoordinator) {
        self.coordinator = coordinator
    }

    public func activate() async {
        if isStopped {
            preconditionFailure("activate() after shutdown(): approval ingress has terminated and cannot be revived")
        }
        active = true
        generation += 1
        if tasks.isEmpty {
            tasks.append(Task { [weak self, weak coordinator] in
                guard let coordinator else { return }
                for await snapshot in await coordinator.makeSnapshotStream() {
                    await self?.enqueue(.presence(snapshot))
                }
            })
            tasks.append(Task { [weak self, port] in
                for await event in port.approvalEvents {
                    await self?.enqueue(.native(event))
                }
            })
        }
        if let snapshot = await coordinator?.latestSnapshot() { await enqueue(.presence(snapshot)) }
    }

    public func deactivate() async {
        active = false
        generation += 1
        queued.removeAll()
        while operations > 0 { await Task.yield() }
        let old = followed
        followed.removeAll()
        known.removeAll()
        await revokeQuestions(questions)
        native.removeAll()
        published.removeAll()
        for id in old {
            let removed = await routeRuntime.removeApprovalRoutes(conversationID: id)
            await coordinator?.invalidateRoutes(removed)
            await port.unfollowApprovals(conversationID: id)
        }
    }

    /// Exit path: terminal state; calling activate() afterwards to revive crashes directly.
    public func shutdown() async {
        isStopped = true
        await deactivate()
        let old = tasks
        tasks.removeAll()
        for task in old { task.cancel() }
        for task in old { await task.value }
    }

    private func enqueue(_ event: Event) async {
        guard active else { return }
        queued.append(event)
        guard !processing else { return }
        processing = true
        defer { processing = false }
        while active, !queued.isEmpty {
            let next = queued.removeFirst()
            switch next {
            case .presence(let snapshot): await process(snapshot)
            case .native(let event): await process(event)
            }
        }
    }

    private func process(_ snapshot: AgentMonitorSnapshot) async {
        guard active else { return }
        operations += 1
        defer { operations -= 1 }
        let epoch = generation
        let terminals = snapshot.presences.values.filter {
            $0.id.product == .codex && $0.surface == .daemonCLI && $0.turns.values.contains { !$0.state.isTerminal }
        }
        let desired = Set(terminals.map { $0.id.productSessionID })
        let removed = followed.subtracting(desired)
        let added = desired.subtracting(followed)
        followed = desired
        for id in removed {
            native.removeValue(forKey: id)
            if let inputs = known.removeValue(forKey: id) {
                for input in inputs {
                    published.removeValue(forKey: input)
                }
                await routeRuntime.drain(requestIDs: inputs)
                await coordinator?.invalidateRoutes(Array(inputs))
            }
            await port.unfollowApprovals(conversationID: id)
        }
        guard active, epoch == generation else { return }
        for id in added {
            guard active, epoch == generation else { return }
            await port.followApprovals(conversationID: id)
        }
        await reconcileQuestions(terminals, epoch: epoch)
        for id in desired {
            guard active, epoch == generation else { return }
            await reconcile(id, snapshot: snapshot, epoch: epoch)
        }
    }

    private func process(_ event: CodexIPCApprovalEvent) async {
        guard active else { return }
        operations += 1
        defer { operations -= 1 }
        let epoch = generation
        switch event {
        case .invalidated(let id):
            guard followed.contains(id) else { return }
            native.removeValue(forKey: id)
            for input in known[id] ?? [] {
                published.removeValue(forKey: input)
            }
            let removed = await routeRuntime.removeApprovalRoutes(conversationID: id)
            await coordinator?.invalidateRoutes(removed)
        case .synchronized(let id, let requests):
            guard followed.contains(id) else { return }
            native[id] = requests
            guard let snapshot = await coordinator?.latestSnapshot(), active, epoch == generation else { return }
            await reconcile(id, snapshot: snapshot, epoch: epoch)
        }
    }

    private func reconcile(_ id: String, snapshot: AgentMonitorSnapshot, epoch: Int) async {
        guard let requests = native[id], followed.contains(id) else { return }
        let sessionID = SessionID(product: .codex, productSessionID: id)
        guard let presence = snapshot.presences[sessionID] else { return }
        var current: Set<UserInputID> = []
        var batch: [AgentObservation] = []
        var unavailable: [UserInputID] = []
        let now = Date()
        for request in requests {
            let turnID = TurnID(sessionID: sessionID, turnKey: request.turnKey)
            let inputID = UserInputID(turnID: turnID, kind: .approval, requestKey: request.route.requestKey)
            current.insert(inputID)
            guard let turn = presence.turns[turnID], !turn.state.isTerminal else { continue }
            if case .userInput(let existing)? = turn.activityLog.activities.first(where: { $0.id == inputID.activityID }), !existing.isPending { continue }
            var capability = request.responseCapability
            if capability == .writeBack,
               !(await routeRuntime.registerApprovalRoute(for: inputID, route: request.route)) {
                capability = .sourceOnly
            }
            guard active, epoch == generation else { return }
            let observation = ApprovalRequestObservation(
                toolActivityKey: request.toolActivityKey, responseCapability: capability,
                prompt: request.prompt, requestKey: inputID.requestKey, resolutionAuthority: .source
            )
            guard published[inputID] != observation else { continue }
            published[inputID] = observation
            if capability == .sourceOnly { unavailable.append(inputID) }
            batch.append(Self.observation(inputID, kind: .approval, at: now, update: .requested(.approval(observation))))
        }
        // After a pause the registry still holds read-only approvals. The first successful sync can settle
        // those owned by the daemon, even when its current list is empty. Hook approvals have their own source.
        let previous = known[id] ?? Set(presence.turns.values.flatMap { turn in
            turn.inputInbox.pendingApprovals.compactMap { $0.resolutionAuthority == .source ? $0.id : nil }
        })
        for removed in previous.subtracting(current) {
            published.removeValue(forKey: removed)
            batch.append(Self.observation(removed, kind: removed.kind, at: now, update: .resolved(.resolvedAtSource)))
        }
        known[id] = current
        guard active, epoch == generation else { return }
        if !batch.isEmpty || !unavailable.isEmpty {
            await coordinator?.ingest(batch, invalidatingRoutes: unavailable)
        }
    }

    private static func observation(
        _ id: UserInputID, kind: UserInputKind, at date: Date, update: UserInputActivityUpdate
    ) -> AgentObservation {
        AgentObservation(
            sessionID: id.sessionID, occurredAt: date, observedAt: date, evidence: .directEvent,
            payload: .activity(turnKey: id.turnID.turnKey, observation: .userInput(
                UserInputActivityObservation(requestKey: id.requestKey, kind: kind, update: update)
            ))
        )
    }

    // The rollout can arrive before ownership is known. Revisit pending questions on discovery
    // and revoke write-back when the active turn or terminal owner changes.
    private func reconcileQuestions(_ terminals: [AgentPresence], epoch: Int) async {
        var pending: Set<UserInputID> = []
        var batch: [AgentObservation] = []
        for presence in terminals {
            guard let turn = presence.currentMainTurn, !turn.state.isTerminal else { continue }
            for activity in turn.activityLog.activities {
                guard case .userInput(let input) = activity, input.isPending,
                      case .question(let request) = input.request,
                      case .assistantMessage = request.anchor else { continue }
                pending.insert(input.id)
                guard !questions.contains(input.id), active, generation == epoch else { continue }
                let labels = Dictionary(uniqueKeysWithValues: request.prompt.questions.map {
                    ($0.id.questionKey, $0.text)
                })
                let route = CodexIPCSteerRoute(questionTextsByKey: labels)
                guard await routeRuntime.registerSteerRoute(for: input.id, route: route) else { continue }
                questions.insert(input.id)
                batch.append(Self.upgradedObservation(from: request, observedAt: Date()))
            }
        }
        await revokeQuestions(questions.subtracting(pending))
        if active, generation == epoch, !batch.isEmpty { await coordinator?.ingest(batch) }
    }

    private func revokeQuestions(_ ids: Set<UserInputID>) async {
        guard !ids.isEmpty else { return }
        questions.subtract(ids)
        await routeRuntime.drain(requestIDs: ids)
        await coordinator?.invalidateRoutes(Array(ids))
    }

    /// Replay the question request in Presence as a `.writeBack` observation.
    /// evidence keeps `.persistedRecord`: same source and same priority as the rollout side,
    /// and the capability upgrade only relies on the capability merge of `merging` (only upgrades, never downgrades).
    private static func upgradedObservation(
        from request: QuestionRequest,
        observedAt: Date
    ) -> AgentObservation {
        AgentObservation(
            sessionID: request.id.sessionID,
            occurredAt: request.requestedAt,
            observedAt: observedAt,
            evidence: .persistedRecord,
            payload: .activity(
                turnKey: request.id.turnID.turnKey,
                observation: .userInput(
                    UserInputActivityObservation(
                        requestKey: request.id.requestKey,
                        kind: .question,
                        update: .requested(
                            .question(
                                QuestionRequestObservation(
                                    anchor: request.anchor,
                                    responseCapability: .writeBack,
                                    prompt: promptObservation(from: request.prompt)
                                )
                            )
                        )
                    )
                )
            )
        )
    }

    private static func promptObservation(
        from prompt: QuestionPrompt
    ) -> QuestionPromptObservation {
        QuestionPromptObservation(
            context: prompt.context,
            questions: prompt.questions.map { item in
                QuestionItemObservation(
                    questionKey: item.id.questionKey,
                    header: item.header,
                    text: item.text,
                    answerMode: modeObservation(from: item.answerMode)
                )
            }
        )
    }

    private static func modeObservation(
        from mode: QuestionAnswerMode
    ) -> QuestionAnswerModeObservation {
        switch mode {
        case .freeText:
            return .freeText
        case .singleChoice(let options):
            return .singleChoice(options: options.map(optionObservation))
        case .multipleChoice(let options):
            return .multipleChoice(options: options.map(optionObservation))
        }
    }

    private static func optionObservation(
        _ option: QuestionOption
    ) -> QuestionOptionObservation {
        QuestionOptionObservation(
            optionKey: option.id.optionKey,
            label: option.label,
            description: option.description,
            allowsFreeform: option.allowsFreeform
        )
    }
}
