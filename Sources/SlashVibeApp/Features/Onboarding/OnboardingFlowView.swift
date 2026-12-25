import SwiftUI
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

/// Onboarding composition adapted to the approved 1280 × 800 desktop canvas.
struct OnboardingFlowView: View {
    @ObserveDebugUIHotReload private var uiHotReload
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appServices: AppServices
    @StateObject private var tutorial = DeviceTutorialCoordinator()
    @EnvironmentObject private var permissions: OnboardingPermissionMonitor
    @State private var pollingID = UUID()
    @State private var finishing = false
    @State private var started = false
    @State private var connectionAdmitted = false
    @State private var tutorialAdmitted = false
    /// The permission page was left and the step is still `.preparation`: the agents page is up.
    @State private var permissionsPassed = false
    @State private var confirmsPermissionSkip = false
    @State private var relaunchGraceEnded = false
    @State private var didRequestScreenRecording = false
    @State private var posturesEntering = true
    @State private var posturesDeparting = false
    @State private var previousStep: DeviceTutorialCoordinator.Step = .preparation
    @State private var collectionPresentationReady = false
    /// The device does not report its focused list row, so finding a session shows both moves in turn.
    @State private var findingSessionMotion = "scroll"
    @FocusState private var inputFocused: Bool
    @ObservedObject private var store: OnboardingStateStore
    private var isPreview = false
    private let green = Theme.Colors.logoAccent
    init(store: OnboardingStateStore) { _store = ObservedObject(wrappedValue: store) }
    #if DEBUG
    init(store: OnboardingStateStore, previewStep: DeviceTutorialCoordinator.Step) {
        _store = ObservedObject(wrappedValue: store)
        isPreview = true
        let coordinator = DeviceTutorialCoordinator()
        coordinator.prepareVisualPreview(step: previewStep)
        _tutorial = StateObject(wrappedValue: coordinator)
        _previousStep = State(initialValue: previewStep)
    }
    #endif
    private var step: DeviceTutorialCoordinator.Step { tutorial.snapshot.step }
    private var leavingPostures: Bool {
        posturesDeparting || (previousStep == .split && step == .statuses)
    }
    private var allPermissions: Bool {
        practicePermissions && permissions.screenRecording == .granted && store.screenRecordingGrantedAtLaunch
    }
    private var preparationPage: OnboardingFlowGate.PreparationPage? {
        OnboardingFlowGate.preparationPage(step: step, isPreview: isPreview,
            signedIn: appServices.credentials.isLoggedIn, accountSkipped: store.accountSkipped,
            permissionsPassed: permissionsPassed)
    }
    private var showsPreparation: Bool { preparationPage != nil }
    private var showsAccount: Bool { preparationPage == .account }
    private var showsAgents: Bool { preparationPage == .agents }
    private var showsConnection: Bool {
        preparationPage == .permissions && store.isFirstRun && !isPreview && allPermissions && !connectionAdmitted
    }
    /// After the screen-recording relaunch the checkpoint is still `.preparation`
    /// and auto-continue fires within the first polls; keep the permission page
    /// off screen meanwhile. It appears if anything is still missing after the grace.
    private var hidesRelaunchPermissionPage: Bool {
        !isPreview && step == .preparation && !showsAgents && store.pendingStep == .permissions && !relaunchGraceEnded
    }
    private var practicePermissions: Bool {
        permissions.microphone == .granted && permissions.accessibilityGranted
    }
    private var deviceReady: Bool {
        let display = appServices.screenCoordinator
        return display.connectionState.phase == .ready && display.tutorialInputAvailable
    }
    private var notice: OnboardingFlowGate.Notice {
        OnboardingFlowGate.notice(step: step, isPreview: isPreview, deviceReady: deviceReady,
            missingPermissions: !practicePermissions || permissions.screenRecording == .denied)
    }
    /// A quiet one-line reminder; each permission's consequence lives on its card.
    private var missingPermissionsText: String {
        var names: [String] = []
        if permissions.microphone != .granted { names.append(OnboardingCopy.microphone) }
        if !permissions.accessibilityGranted { names.append(OnboardingCopy.accessibility) }
        if permissions.screenRecording == .denied { names.append(OnboardingCopy.screen) }
        return OnboardingCopy.missingPermissionsSummary(names.joined(separator: "\u{3001}")) // Chinese enumeration comma
    }
    var body: some View {
        Group {
            let _ = interfaceLocale
            GeometryReader { window in
                GeometryReader { geometry in
                    canvas(size: geometry.size)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay(alignment: .top) {
                            #if DEBUG
                            if isPreview {
                                Text("Onboarding Preview · \(Int(window.size.width)) × \(Int(window.size.height)) pt")
                                    .font(.system(size: 10)).foregroundStyle(.gray)
                                    .allowsHitTesting(false)
                            }
                            #endif
                        }
                        .overlayPreferenceValue(OnboardingControllerAnchor.self) { anchors in
                            if anchors.controller != nil, let viewport = anchors.viewport, !showsPreparation, step != .collection, step != .split, step != .complete, !leavingPostures {
                                OnboardingControllerTransition(
                                    viewport: geometry.size,
                                    entersFromSplit: step == .statuses,
                                    reduceMotion: reduceMotion,
                                    step: step, pageName: tutorial.devicePage,
                                    lastListFocus: tutorial.lastListFocus, displayedMotion: presentationMotion,
                                    loopsMotion: !tutorial.isFindingSession,
                                    onMotionFinished: { finished in
                                        guard tutorial.isFindingSession else { return }
                                        findingSessionMotion = finished == "scroll" ? "right" : "scroll"
                                    }
                                )
                                .mask { Path { $0.addRect(geometry[viewport]) } }
                            }
                        }
                }
                .frame(width: OnboardingCanvasLayout.size.width, height: OnboardingCanvasLayout.size.height)
                .scaleEffect(OnboardingCanvasLayout.scale(in: window.size))
                .frame(width: window.size.width, height: window.size.height)
            }
            .background(.black)
            .onAppear { if !isPreview { permissions.startPolling(owner: pollingID) } }
            .task {
                tutorial.setPracticeContent(localizedPracticeContent)
                guard !started, !isPreview else { return }
                started = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1500))
                    relaunchGraceEnded = true
                }
                let saved = store.savedTutorial
                let requiresConnection = store.isFirstRun
                await appServices.onboardingVoicePreview.prepareTutorial(tutorial)
                tutorial.finishRequested = { finish(skipped: !tutorial.canCompleteFormally) }
                if !requiresConnection {
                    connectionAdmitted = true
                    admitTutorial(saved)
                }
                var nextConnectionCheck = ContinuousClock.now
                while !Task.isCancelled && !finishing {
                    let display = appServices.screenCoordinator
                    let power = appServices.txPowerCoordinator
                    if !connectionAdmitted {
                        if display.connectionState.phase == .ready && ContinuousClock.now >= nextConnectionCheck {
                            await power.load()
                            nextConnectionCheck = ContinuousClock.now.advanced(by: .seconds(5))
                        }
                        guard !Task.isCancelled else { return }
                        if OnboardingFlowGate.connectionConfirmed(
                            state: display.connectionState,
                            hasVerifiedDeviceCommunication: power.hasVerifiedDeviceCommunication
                        ) {
                            connectionAdmitted = true
                        }
                    }
                    if connectionAdmitted && allPermissions && !tutorialAdmitted { admitTutorial(saved) }
                    if step == .preparation {
                        if OnboardingFlowGate.continuesAutomatically(page: preparationPage, allPermissions: allPermissions,
                            connectionConfirmed: connectionAdmitted, sceneActive: scenePhase == .active) {
                            leavePermissionPage()
                        }
                    } else {
                        await appServices.onboardingVoicePreview.pollTutorialDevice()
                        tutorial.setReady(OnboardingFlowGate.practiceReady(step: step, deviceReady: deviceReady,
                            microphone: permissions.microphone == .granted))
                        if display.tutorialBoardAcknowledged { tutorial.acknowledgePracticeBoard() }
                    }
                    try? await Task.sleep(for: [.scroll, .scenarios].contains(step) ? .milliseconds(100) : .milliseconds(500))
                }
            }
            .onChange(of: interfaceLocale) { _ in tutorial.setPracticeContent(localizedPracticeContent) }
            .onChange(of: appServices.credentials.signIn) { _ in
                // The account card shows the result; the avatar menu must not open after onboarding for it.
                _ = appServices.credentials.takeAccountMenuRequest()
            }
            .onChange(of: tutorial.snapshot) { state in
                if tutorialAdmitted && !finishing && !isPreview { store.saveTutorial(state) }
            }
            .onChange(of: step) { next in
                posturesDeparting = previousStep == .split && next == .statuses
                previousStep = next
                posturesEntering = next == .split
                inputFocused = next == .voice
                collectionPresentationReady = false
            }
            .onChange(of: tutorial.isFindingSession) { _ in findingSessionMotion = "scroll" }
            .onChange(of: tutorial.replayToken) { _ in
                if step == .collection || step == .split {
                    posturesEntering = step == .split
                    posturesDeparting = false
                }
                collectionPresentationReady = false
            }
            .alert(OnboardingCopy.skipPermissionsTitle, isPresented: $confirmsPermissionSkip) {
                // Esc answers the cancel role, so it only closes the dialog; signing in stays on the account card.
                Button(showsAccount ? OnboardingCopy.back : OnboardingCopy.skipPermissionsBack, role: .cancel) {}
                Button(OnboardingCopy.skipPermissionsContinue) {
                    if showsAccount { store.setAccountSkipped(true) } else { leavePermissionPage() }
                }
            } message: {
                Text((showsAccount ? [OnboardingCopy.accountOff] : missingPermissionEffects).joined(separator: "\n"))
            }
            .onDisappear {
                tutorial.finishRequested = nil
                permissions.stopPolling(owner: pollingID)
                if !finishing && !isPreview { Task { await appServices.onboardingVoicePreview.finishTutorial(false) } }
            }
        }.debugUIHotReloadable()
    }
    @ViewBuilder
    private func canvas(size: CGSize) -> some View {
        if hidesRelaunchPermissionPage {
            Color.black
        } else if !showsPreparation && step == .collection {
            ZStack {
                OnboardingCollectionStage(
                    size: size,
                    isFinished: tutorial.packingFinished,
                    reduceMotion: reduceMotion,
                    isActive: scenePhase == .active,
                    onFinished: { tutorial.markPackingScreenClear() },
                    onLeftAligned: { collectionPresentationReady = true; tutorial.markIntroVisible() }
                )
                .id(tutorial.replayToken)
                if collectionPresentationReady {
                    teachingCanvas(width: size.width)
                }
            }
            .clipped()
        } else {
            teachingCanvas(width: size.width)
                // Keep the first-column anchor, but remove every other visual
                // immediately when its movie starts. No fading or layout shift.
                .opacity(leavingPostures && !showsPreparation ? 0 : 1)
                .transaction { if leavingPostures { $0.animation = nil } }
                .allowsHitTesting(!leavingPostures || showsPreparation)
                .accessibilityHidden(leavingPostures && !showsPreparation)
                .overlayPreferenceValue(OnboardingPostureAnchor.self) { anchor in
                    if let anchor, (posturesEntering && step == .split) || leavingPostures {
                        GeometryReader { geometry in
                            let compact = OnboardingPosturesLayout.productRect(in: geometry[anchor])
                            let expanded = OnboardingPosturesLayout.introRect(in: size)
                            if leavingPostures {
                                OnboardingSplitStage(size: size, reduceMotion: reduceMotion,
                                    isActive: scenePhase == .active, fromProductRect: compact,
                                    onFinished: { posturesDeparting = false })
                                    .id(tutorial.replayToken)
                            } else {
                                OnboardingPostureTransfer(from: expanded, to: compact,
                                    reduceMotion: reduceMotion) {
                                    posturesEntering = false
                                    tutorial.markSplitVisible()
                                }
                            }
                        }.allowsHitTesting(false)
                    }
                }
        }
    }

    private func teachingCanvas(width: CGFloat) -> some View {
        VStack(spacing: n(0)) {
            HStack {
                Image("OnboardingLogo").resizable().scaledToFit().frame(width: n(111), height: n(18.372))
                Spacer()
                InterfaceLanguageMenu()
                Text(OnboardingCopy.gettingStarted).font(font(20)).foregroundStyle(.white.opacity(0.6))
            }.frame(height: n(28)).padding(.top, n(60))
            GeometryReader { contentGeometry in
                Group {
                    if (step == .split || leavingPostures) && !showsPreparation {
                        rightContent
                            .frame(maxWidth: .infinity)
                            .frame(height: contentGeometry.size.height, alignment: .center)
                    } else if step == .complete && !showsPreparation {
                        HStack(alignment: .center, spacing: n(64)) {
                            rightContent
                                .frame(maxWidth: n(440), alignment: .leading)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            deviceArtwork
                                .frame(width: n(540))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        }.frame(height: contentGeometry.size.height)
                    } else if showsAgents {
                        OnboardingAgentList(store: appServices.hookIntegration)
                            .frame(maxWidth: .infinity)
                            .frame(height: contentGeometry.size.height, alignment: .top)
                    } else if showsPreparation {
                        HStack(alignment: .center, spacing: n(40)) {
                            leftContent
                                .frame(width: (width - n(128)) * 0.51, alignment: .leading)
                                .frame(height: n(560), alignment: .top)
                                .offset(y: n(200))
                            rightContent
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, n(36))
                        .frame(minHeight: contentGeometry.size.height, alignment: .center)

                    } else if step == .collection {
                        HStack(alignment: .center, spacing: n(40)) {
                            leftContent
                                .frame(width: width - n(128 + 40 + 640), alignment: .center)
                                .frame(maxHeight: .infinity, alignment: .center)
                            rightContent
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        }
                        .frame(height: contentGeometry.size.height)
                    } else {
                        HStack(alignment: .center, spacing: n(40)) {
                            leftContent
                                .frame(width: width - n(128 + 40 + 640), alignment: .center)
                                .frame(height: n(560), alignment: .center)
                            rightContent
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: n(560), alignment: .top)
                                // Every text-only lesson shares the same L1 title origin.
                                // Software examples keep the higher heading band.
                                .offset(y: hasSoftwareWindow ? 0 : n(200))
                        }
                        // A viewport-derived anchor, independent of each page's text height.
                        .padding(.top, max(n(24), (contentGeometry.size.height - n(560)) / 2))
                        .padding(.bottom, n(24))
                        .frame(minHeight: contentGeometry.size.height, alignment: .top)
                    }
                }
                    .transformAnchorPreference(key: OnboardingControllerAnchor.self, value: .bounds) { anchors, viewport in
                        anchors.viewport = viewport
                    }
            }
            Text(notice == .missingPermissions ? missingPermissionsText : OnboardingCopy.reconnect)
                .font(font(14)).foregroundStyle(notice == .missingPermissions ? Theme.Colors.textMuted : green)
                .lineLimit(1)
                .opacity(notice == .none ? 0 : 1)
                .accessibilityHidden(notice == .none)
                .frame(height: n(28)).padding(.bottom, n(12))
            HStack(spacing: n(32)) {
                Button { goBack() } label: {
                    HStack(spacing: n(8)) {
                        Image(systemName: "chevron.left").font(.system(size: 10))
                        Text(OnboardingCopy.back)
                    }
                }
                .buttonStyle(.svText)
                .disabled(showsPreparation ? !canGoBackInPreparation : !tutorial.canGoBack)
                Spacer()
                if step != .complete {
                    if !isPreview {
                        Button(OnboardingCopy.skip) { finish(skipped: true) }.buttonStyle(.svText)
                    }
                    Button { goForward() } label: {
                        HStack(spacing: n(8)) {
                            Text(OnboardingCopy.next)
                            Image(systemName: "chevron.right").font(.system(size: 10))
                        }
                    }
                    .buttonStyle(.svText)
                    .disabled(!canGoForward)
                    .help(OnboardingCopy.next)
                }
            }.font(font(20)).foregroundStyle(Color(hex: 0xE8EEF1).opacity(0.6))
                .frame(height: n(28)).disabled(finishing)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color(hex: 0x2E2E2E))
                    Rectangle().fill(green).frame(width: geometry.size.width * OnboardingFlowGate.progress(step: step, page: preparationPage))
                }
            }.frame(height: n(2)).padding(.top, n(26)).padding(.bottom, n(30))
        }.padding(.horizontal, n(64)).foregroundStyle(Color(hex: 0xE8EEF1))
    }
    private var canGoForward: Bool { OnboardingFlowGate.canGoForward(step: step, isPreview: isPreview) }
    private func goForward() {
        guard canGoForward else { return }
        #if DEBUG
        if isPreview { tutorial.advanceVisualPreview(); return }
        #endif
        if step == .preparation {
            if showsAgents { tutorial.continueFromPreparation() }
            else if !showsAccount && missingPermissionEffects.isEmpty { leavePermissionPage() }
            else { confirmsPermissionSkip = true }
        } else {
            tutorial.advanceManually()
        }
    }
    /// Next, the confirmed skip and the automatic continue all leave the permission page here.
    /// A checkpoint past `.preparation` resumes its lesson; otherwise the agents page follows.
    private func leavePermissionPage() {
        admitTutorial(store.savedTutorial)
        if step == .preparation { permissionsPassed = true }
    }
    /// Consequences are explained only when the user chooses to continue without them.
    private var missingPermissionEffects: [String] {
        var effects: [String] = []
        if permissions.microphone != .granted { effects.append(OnboardingCopy.microphoneOff) }
        if !permissions.accessibilityGranted { effects.append(OnboardingCopy.accessibilityOff) }
        if permissions.screenRecording == .denied { effects.append(OnboardingCopy.screenOff) }
        return effects
    }
    /// Resumes a saved checkpoint once. A checkpoint still at `.preparation`
    /// leaves the page to the explicit/automatic continue paths.
    private func admitTutorial(_ saved: DeviceTutorialCoordinator.Snapshot?) {
        guard !tutorialAdmitted else { return }
        tutorialAdmitted = true
        if let saved { tutorial.restore(saved) }
    }
    private func goBack() {
        #if DEBUG
        if isPreview {
            let previous = step.rawValue - 1
            if let target = DeviceTutorialCoordinator.Step(rawValue: previous), target != .preparation {
                tutorial.prepareVisualPreview(step: target)
            }
            return
        }
        #endif
        if showsAgents {
            guard let target = agentsBackTarget else { return }
            permissionsPassed = false
            if target == .account { store.setAccountSkipped(false) }
        } else if returnsToAccount {
            store.setAccountSkipped(false)
        } else {
            tutorial.back()
        }
    }
    /// Back on a preparation page can reopen an account page that Next left signed out.
    private var returnsToAccount: Bool {
        step == .preparation && store.accountSkipped && !appServices.credentials.isLoggedIn
    }
    private var agentsBackTarget: OnboardingFlowGate.PreparationPage? {
        OnboardingFlowGate.agentsBackTarget(allPermissions: allPermissions,
            connectionConfirmed: connectionAdmitted, returnsToAccount: returnsToAccount)
    }
    private var canGoBackInPreparation: Bool { showsAgents ? agentsBackTarget != nil : returnsToAccount }

    @ViewBuilder private var leftContent: some View {
        if showsPreparation {
            VStack(alignment: .leading, spacing: n(36)) {
                if showsAccount { heading(OnboardingCopy.accountTitle, OnboardingCopy.accountSubtitle) }
                else {
                heading(showsConnection ? OnboardingCopy.connectionTitle : (store.offersScreenRecordingRestart(for: permissions.screenRecording) ? CreatorCopy.restartTitle : OnboardingCopy.prepareTitle),
                    showsConnection ? OnboardingCopy.connectDevice : OnboardingCopy.prepareSubtitle)
                }
                if showsAccount {
                    Text(OnboardingCopy.accountContinue).font(font(20)).foregroundStyle(green)
                } else if store.isFirstRun && !isPreview && !connectionAdmitted {
                    OnboardingConnectionHint(device: appServices.screenCoordinator, power: appServices.txPowerCoordinator)
                        .font(font(20))
                } else {
                    Text(OnboardingCopy.autoContinue).font(font(20)).foregroundStyle(green)
                }
            }
        } else if step == .complete {
            deviceArtwork
        } else if step == .collection {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: OnboardingIntroLayout.videoSize.height)
                .accessibilityLabel(OnboardingCopy.collectionTitle)
        } else {
            Color.clear
                .frame(width: OnboardingControllerLayout.displaySize.width, height: OnboardingControllerLayout.displaySize.height)
                .anchorPreference(key: OnboardingControllerAnchor.self, value: .bounds) { OnboardingLayoutAnchors(controller: $0) }
                .accessibilityLabel(action)
        }
    }

    @ViewBuilder private var rightContent: some View {
        if showsAccount { OnboardingAccountCard(credentials: appServices.credentials) }
        else if showsConnection { deviceArtwork }
        // Next, Back, Skip and the automatic continue all remove the cards, and the guide leaves with them.
        else if showsPreparation { permissionCards.onDisappear { permissions.dismissSettingsGuide() } }
        else if step == .split || leavingPostures { posturesContent }
        else if step == .complete {
            VStack(alignment: .leading, spacing: n(24)) {
                OnboardingTeachingHeading(title: OnboardingCopy.readyTitle, subtitle: OnboardingCopy.readySubtitle,
                    action: OnboardingCopy.startUsingHint)
                Text(OnboardingCopy.capabilities).font(font(18, weight: "Light"))
                primary(OnboardingCopy.openApp, disabled: isPreview) {
                    finish(skipped: !tutorial.canCompleteFormally)
                }
            }
        } else if step == .collection {
            sixStatesPanel(continueWithButton2: true)
        } else if step == .statuses {
            keysPanel
        } else {
            VStack(alignment: .leading, spacing: hasSoftwareWindow ? OnboardingMockLayout.sectionSpacing : n(20)) {
                instructionHeading
                if step == .request {
                    if tutorial.clarificationPhase == .priority {
                        Text(OnboardingCopy.freshnessRule).font(font(18, weight: "Light"))
                        Text(OnboardingCopy.focusRule).font(font(16)).foregroundStyle(.white.opacity(0.6))
                    }
                } else if step == .scenarios {
                    scenarioGuidance
                    OnboardingScenarioPreview(index: tutorial.snapshot.scenarioIndex)
                } else {
                    Group {
                        if presentsVoiceComposer { conversation }
                        else if step == .openConversation && tutorial.snapshot.hostConversationOpened != true {
                            // Keep this hardware instruction in the centered title band.
                            // Mount the app conversation only after DETAIL requests it.
                            EmptyView()
                        }
                        else if step == .scroll || step == .result {
                            EmptyView()
                        }
                        else {
                            OnboardingKeyText.text(step == .select ? CreatorCopy.practiceReturn(sessionTitle: practiceCard.title) : CreatorCopy.practiceContinue, iconSize: n(20))
                                .font(font(20, weight: "Light"))
                                .foregroundStyle(.white.opacity(0.6))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.top, hasSoftwareWindow || step == .scroll ? 0 : n(24))
                }
            }
        }
    }

    /// The only page that labels the keys; lessons refer back to them by name and glyph.
    private var keysPanel: some View {
        VStack(alignment: .leading, spacing: n(20)) {
            OnboardingTeachingHeading(title: OnboardingCopy.keysTitle, subtitle: OnboardingCopy.keysSubtitle,
                action: OnboardingCopy.confirmHint)
            VStack(alignment: .leading, spacing: n(14)) {
                ForEach([OnboardingCopy.captureHint, OnboardingCopy.sendHint, OnboardingCopy.cancelOrUndoHint], id: \.self) { line in
                    OnboardingKeyText.text(line, iconSize: n(20)).font(font(16, weight: "Medium"))
                        .foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var posturesContent: some View {
        VStack(spacing: n(28)) {
            VStack(spacing: n(16)) {
                OnboardingUsagePosturesView.directionHeading.font(font(48, weight: "Medium"))
                    .frame(height: n(56))
                Text(CreatorCopy.directionHint).font(font(24, weight: "Light"))
                    .frame(height: n(56))
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            OnboardingUsagePosturesView(hidesFirstProduct: posturesEntering || leavingPostures)
            OnboardingKeyText.text(OnboardingCopy.confirmHint, iconSize: n(20))
                .font(font(16)).foregroundStyle(green)
        }
    }

    private var instructionHeading: some View {
        OnboardingTeachingHeading(
            eyebrow: chapter,
            title: presentsVoiceComposer ? voiceTitle : (step == .scenarios ? OnboardingCopy.scenariosTitle : instructionTitle),
            subtitle: presentsVoiceComposer ? voiceHint : (step == .scenarios ? OnboardingCopy.scenariosSubtitle : instructionSubtitle),
            action: hasSoftwareWindow && step != .result ? "" : action,
            containsWindow: hasSoftwareWindow
        )
    }

    /// The three things the tutorial teaches, in the order the completion page lists them.
    private var chapter: String {
        switch step {
        case .voice, .scenarios: OnboardingCopy.chapterVoice
        case .request, .result: OnboardingCopy.chapterDecide
        default: presentsVoiceComposer ? OnboardingCopy.chapterVoice : OnboardingCopy.chapterBrowse
        }
    }

    private var voiceTitle: String {
        if tutorial.snapshot.failure { return CreatorCopy.voiceFailedTitle }
        if appServices.recording.isRecordingFlowActive { return OnboardingCopy.recordingTitle }
        if tutorial.isHoldingResponse { return OnboardingCopy.resultTitle }
        if appServices.recording.isBusyWithoutStopAction { return CreatorCopy.voiceProcessing }
        if !tutorial.snapshot.draft.isEmpty { return CreatorCopy.voiceRefinedTitle }
        return OnboardingCopy.voiceTitle
    }
    private var voiceHint: String {
        if tutorial.snapshot.failure { return OnboardingCopy.voiceRetry }
        if appServices.recording.isRecordingFlowActive { return OnboardingCopy.recordingSubtitle }
        if tutorial.isHoldingResponse { return OnboardingCopy.voiceSubmittedHint }
        if appServices.recording.isBusyWithoutStopAction { return CreatorCopy.voiceProcessingHint }
        return tutorial.snapshot.draft.isEmpty ? OnboardingCopy.voiceSubtitle : CreatorCopy.voiceRefinedHint
    }

    // Mount the final composer layout immediately on host-open. Native focus
    // advances the lesson without replacing the mock window or its NSTextView.
    private var presentsVoiceComposer: Bool {
        step == .voice || (step == .openConversation && tutorial.snapshot.hostConversationOpened == true)
    }

    private var hasSoftwareWindow: Bool {
        if step == .openConversation { return tutorial.snapshot.hostConversationOpened == true }
        return [.voice, .scenarios].contains(step)
    }

    private var deviceArtwork: some View {
        let bounds = OnboardingMotionGeometry.collectionBounds
        let scale = OnboardingIntroLayout.videoSize.width / OnboardingMotionGeometry.sourceSize.width
        return OnboardingMotionView(resource: "collection", paused: true, crop: bounds, loops: false, pinToEnd: true)
            .frame(width: bounds.width * scale, height: bounds.height * scale)
            .allowsHitTesting(false)
    }

    private var permissionCards: some View {
        VStack(spacing: n(24)) {
            permissionCard(OnboardingCopy.microphone, OnboardingCopy.microphoneHint, granted: permissions.microphone == .granted) {
                if permissions.microphone == .denied { permissions.openSystemSettings(for: .microphone) } else { permissions.requestMicrophone() }
            }
            permissionCard(OnboardingCopy.accessibility, OnboardingCopy.accessibilityHint, granted: permissions.accessibilityGranted) {
                if store.accessibilityPrompted { permissions.openSystemSettings(for: .accessibility) }
                else { store.markAccessibilityPrompted(); permissions.requestAccessibility() }
            }
            let recovery = permissions.screenRecording.recoveryHint
            OnboardingPermissionCard(title: OnboardingCopy.screen, hint: recovery ?? OnboardingCopy.screenHint,
                granted: permissions.screenRecording == .granted, actionLabel: recovery == nil ? OnboardingCopy.enable : CreatorCopy.settings) {
                savePermissionCheckpoint()
                if didRequestScreenRecording || recovery != nil {
                    permissions.openSystemSettings(for: .screen)
                } else {
                    didRequestScreenRecording = true
                    permissions.requestScreenRecording()
                }
            }.disabled(isPreview)
            if store.offersScreenRecordingRestart(for: permissions.screenRecording) {
                Button(L10n.AppOnboarding.onboardingPermissionsScreenRecordingRestart) {
                    guard !isPreview else { return }
                    savePermissionCheckpoint()
                    appServices.requestRelaunch?()
                }.buttonStyle(.svText).foregroundStyle(green)
            }
        }
    }
    private func savePermissionCheckpoint() {
        if step != .preparation || store.savedTutorial == nil { store.saveTutorial(tutorial.snapshot) }
        store.setPendingStep(.permissions)
    }
    private func permissionCard(_ title: String, _ hint: String, granted: Bool, action: @escaping () -> Void) -> some View {
        OnboardingPermissionCard(title: title, hint: hint, granted: granted, action: action).disabled(isPreview)
    }
    private var localizedPracticeContent: OnboardingPracticeContent {
        .init(title: OnboardingCopy.practiceTitle, prompt: OnboardingCopy.practiceContextPrompt,
              context: OnboardingCopy.practiceContext, suggestedPrompt: OnboardingCopy.suggestedPrompt,
              received: OnboardingCopy.practiceReceived, confirmed: OnboardingCopy.practiceConfirmed,
              waitingTitle: OnboardingCopy.waitingTitle, waitingPrompt: OnboardingCopy.waitingPrompt,
              waitingContext: OnboardingCopy.waitingContext,
              clarificationOptions: [OnboardingCopy.clarificationEmpty, OnboardingCopy.clarificationFailure,
                                     OnboardingCopy.clarificationTimeout])
    }
    private var practiceCard: TaskCardSnapshot { tutorial.board.cards[1] }
    private var scenarioGuidance: some View {
        VStack(alignment: .leading, spacing: OnboardingMockLayout.hintSpacing) {
            HStack(spacing: n(20)) {
                ForEach(0..<3) { index in
                    Button([OnboardingCopy.email, OnboardingCopy.document, OnboardingCopy.chat][index]) { tutorial.selectScenario(index) }
                        .buttonStyle(.svText).foregroundStyle(index == tutorial.snapshot.scenarioIndex ? green : .white.opacity(0.6))
                }
                Spacer(minLength: n(12))
                OnboardingKeyText.text(OnboardingCopy.finishExamplesHint, iconSize: n(18))
                    .font(font(14)).foregroundStyle(green)
                    .fixedSize(horizontal: true, vertical: false)
            }.font(font(16)).frame(height: OnboardingMockLayout.hintRowHeight)
            Text([OnboardingCopy.emailText, OnboardingCopy.documentText, OnboardingCopy.chatText][tutorial.snapshot.scenarioIndex])
                .font(font(18, weight: "Light"))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: OnboardingMockLayout.scenarioGuidanceHeight, alignment: .topLeading)
    }

    private var voiceGuidance: some View {
        VStack(alignment: .leading, spacing: OnboardingMockLayout.hintSpacing) {
            hardwareHint("Dictate", OnboardingCopy.captureHint,
                emphasis: tutorial.voiceExercise != .submit, uniform: true)
            hardwareHint("Send", OnboardingCopy.sendHint,
                emphasis: tutorial.voiceExercise == .submit, uniform: true)
            hardwareHint("Cancel", OnboardingCopy.cancelOrUndoHint, emphasis: false, uniform: true)
            Text(OnboardingCopy.suggestedPromptLabel + ": “" + tutorial.practiceContent.suggestedPrompt + "”")
                .font(font(14)).foregroundStyle(.white.opacity(0.72))
                .lineLimit(2).frame(height: OnboardingMockLayout.promptHeight, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: OnboardingMockLayout.guidanceHeight, alignment: .topLeading)
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: OnboardingMockLayout.sectionSpacing) {
            voiceGuidance
            VStack(alignment: .leading, spacing: 0) {
                OnboardingCodexPreview(
                    conversationTitle: practiceCard.title,
                    recording: appServices.recording.isRecordingFlowActive,
                    processing: appServices.recording.isBusyWithoutStopAction && !tutorial.isHoldingResponse
                ) {
                    OnboardingPracticeInput(tutorial: tutorial, editable: step == .voice && !tutorial.isHoldingResponse,
                        text: tutorial.snapshot.draft, requestFocus: true, usesLightSurface: true)
                }
                let failureMessage = tutorial.snapshot.failure
                    ? (appServices.recording.failureMessage.map(L10n.resolve) ?? OnboardingCopy.voiceRetry) : ""
                // Same footer band as the software example caption: the window
                // never moves when a recording error appears or clears.
                Text(failureMessage).font(font(14)).foregroundStyle(Theme.Colors.error)
                    .lineLimit(2).help(failureMessage).accessibilityLabel(failureMessage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: OnboardingMockLayout.footerHeight, alignment: .center)
                    .opacity(tutorial.snapshot.failure ? 1 : 0)
                    .accessibilityHidden(!tutorial.snapshot.failure)
            }
        }
    }
    @ViewBuilder
    private func hardwareHint(_ icon: String, _ text: String, emphasis: Bool, uniform: Bool = false) -> some View {
        if !uniform {
            OnboardingActionHint(text: text)
        } else {
            OnboardingKeyText.text(text, iconSize: n(20)).font(font(16, weight: "Medium"))
                .foregroundStyle(.white.opacity(emphasis ? 0.95 : 0.6)).lineLimit(2)
            .frame(minHeight: OnboardingMockLayout.hintRowHeight, alignment: .leading)
        }
    }
    private func heading(_ title: String, _ subtitle: String) -> some View {
        OnboardingTeachingHeading(title: title, subtitle: subtitle)
    }
    private func primary(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action).font(font(22, weight: "Bold"))
            .buttonStyle(OnboardingGlowButtonStyle())
            .frame(width: n(step == .complete ? 223 : 199), height: n(54)).disabled(disabled)
    }
    private func font(_ size: CGFloat, weight: String = "Regular") -> Font { Typography.onboarding(size: size, weight: weight == "Light" ? .light : weight == "Medium" ? .medium : weight == "Bold" ? .bold : .regular) }
    private var presentationMotion: String? {
        if step == .voice, appServices.recording.isBusyWithoutStopAction { return nil }
        // The packaged scroll clip contains down then up in one continuous loop, for context
        // browsing and finding a session on the list; answering the question starts with the down clip.
        if step == .scenarios { return "result" } // Packaged left/right demonstration.
        if tutorial.isFindingSession { return findingSessionMotion }
        return tutorial.teachingMotion
    }
    private var action: String {
        if [.select, .detail, .scroll].contains(step), tutorial.teachingMotion == nil { return "" }
        if tutorial.awaitsConfirmationReply { return OnboardingCopy.submittedFeedback }
        if step == .split { return OnboardingCopy.button2 }
        if step == .statuses { return OnboardingCopy.confirmHint }
        if step == .result { return OnboardingCopy.confirmHint }
        if tutorial.isFindingSession { return OnboardingCopy.findSession }
        if step == .request && tutorial.clarificationPhase == .answer && !tutorial.isRecoveringPath {
            return OnboardingCopy.clarificationHint
        }
        switch tutorial.teachingMotion {
        case "left": return OnboardingCopy.left
        case "scroll": return OnboardingCopy.upDown
        case "button1": return OnboardingCopy.button1
        case "button2": return OnboardingCopy.button2
        case "button3": return OnboardingCopy.motionCancel
        default: return OnboardingCopy.right
        }
    }
    private var instructionTitle: String {
        switch step {
        case .select: return OnboardingCopy.selectTitle
        case .detail: return OnboardingCopy.detailTitle
        case .scroll:
            // The session was already opened once; back on the list the lesson keeps its title.
            if tutorial.isFindingSession { return OnboardingCopy.scrollTitle }
            switch tutorial.teachingMotion {
            case "left": return OnboardingCopy.returnToPracticeTitle
            case "scroll": return OnboardingCopy.scrollTitle
            default: return OnboardingCopy.detailTitle
            }
        case .openConversation: return OnboardingCopy.openTitle
        case .result:
            return tutorial.snapshot.confirmedRequest ? OnboardingCopy.clarificationResultTitle : OnboardingCopy.clarificationTitle
        case .request:
            switch tutorial.clarificationPhase {
            case .returnToList: return OnboardingCopy.returnListTitle
            case .priority: return OnboardingCopy.waitingPriorityTitle
            case .answer: return OnboardingCopy.clarificationTitle
            }
        default: return OnboardingCopy.resultTitle
        }
    }
    private var instructionSubtitle: String {
        if tutorial.isAwaitingPracticeConfirmation { return "" }
        if [.detail, .scroll].contains(step), tutorial.teachingMotion == nil { return "" }
        // Recovery/navigation instructions must describe the same action as the
        // cue and movie, even when the user has returned to the device list.
        if tutorial.isFindingSession, tutorial.pressedKeyTwoOnList {
            return OnboardingCopy.keyTwoOnListSubtitle(
                sessionTitle: step == .request ? tutorial.board.cards[0].title : practiceCard.title)
        }
        if [.detail, .scroll, .openConversation].contains(step), tutorial.isFindingSession {
            // The lesson keeps its title; the device is back on the list.
            return OnboardingCopy.openFromListSubtitle(sessionTitle: practiceCard.title)
        }
        if [.select, .detail, .scroll, .openConversation].contains(step) {
            if tutorial.isFindingSession { return OnboardingCopy.selectSubtitle(sessionTitle: practiceCard.title) }
            if tutorial.teachingMotion == "left" { return OnboardingCopy.returnListSubtitle(sessionTitle: practiceCard.title) }
        }
        switch step {
        case .select: return OnboardingCopy.selectSubtitle(sessionTitle: practiceCard.title)
        case .detail: return OnboardingCopy.detailSubtitle(sessionTitle: practiceCard.title)
        case .scroll: return OnboardingCopy.scrollSubtitle
        case .openConversation: return OnboardingCopy.openSubtitle(sessionTitle: practiceCard.title)
        case .request:
            if tutorial.isRecoveringPath, tutorial.teachingMotion == "left" {
                return OnboardingCopy.returnListSubtitle(sessionTitle: tutorial.board.cards[0].title)
            }
            if tutorial.isFindingSession, tutorial.clarificationPhase == .answer {
                return OnboardingCopy.selectSubtitle(sessionTitle: tutorial.board.cards[0].title)
            }
            switch tutorial.clarificationPhase {
            case .returnToList: return OnboardingCopy.returnListSubtitle(sessionTitle: tutorial.board.cards[0].title)
            case .priority: return OnboardingCopy.waitingPrioritySubtitle(sessionTitle: tutorial.board.cards[0].title)
            case .answer: return OnboardingCopy.clarificationSubtitle
            }
        default:
            return tutorial.snapshot.confirmedRequest
                ? OnboardingCopy.resultSubtitle(sessionTitle: tutorial.board.cards[0].title)
                : OnboardingCopy.resultBrowseSubtitle(sessionTitle: tutorial.board.cards[0].title)
        }
    }
    @ViewBuilder
    private func sixStatesPanel(continueWithButton2: Bool) -> some View {
        VStack(alignment: .leading, spacing: n(20)) {
            OnboardingTeachingHeading(title: OnboardingCopy.statusTitle, subtitle: OnboardingCopy.statusSubtitle,
                action: continueWithButton2 ? OnboardingCopy.confirmHint : OnboardingCopy.statusAction)
            OnboardingStatusLegend()
        }
    }
    private func finish(skipped: Bool) {
        guard !finishing, !isPreview else { return }
        guard skipped || tutorial.canCompleteFormally else { return }
        finishing = true
        if skipped {
            SlashVibeLog.log("onboarding finished as skipped missing=\(tutorial.formalCompletionGaps.joined(separator: ","))", category: .ui)
        }
        Task {
            await appServices.onboardingVoicePreview.finishTutorial(true)
            store.finishTutorial(skipped: skipped)
        }
    }
}
