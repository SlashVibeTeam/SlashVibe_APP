import ApplicationServices
import AppKit
import Foundation
import SlashVibeDomain

public actor SystemWindowSwitcher: WindowSwitchPort {
    private let system: any WindowSwitchSystem
    private let previewPublisher: (any WindowSwitchPreviewPort)?
    private var switching = false
    private var activeRing: (order: [String], selectedIndex: Int, updatedAt: ContinuousClock.Instant)?
    private var previewHideTask: Task<Void, Never>?

    private static let ringReuseWindow: Duration = .seconds(2)
    private static let previewHideDelay: Duration = .milliseconds(1200)

    public init(
        applicationTracker: FrontmostApplicationTracker,
        previewPublisher: (any WindowSwitchPreviewPort)? = nil
    ) {
        self.system = MacWindowSwitchSystem(applicationTracker: applicationTracker)
        self.previewPublisher = previewPublisher
    }

    init(system: any WindowSwitchSystem, previewPublisher: (any WindowSwitchPreviewPort)? = nil) {
        self.system = system
        self.previewPublisher = previewPublisher
    }

    public func switchWindow(direction: WindowSwitchDirection) async -> WindowSwitchOutcome {
        // Physical input owns turn order. A second caller during a preview must leave
        // that preview and the pending selection intact.
        guard !switching else {
            SlashVibeLog.log("window switch already in progress", category: .hardware, level: .warning)
            return .unavailable
        }
        switching = true
        defer { switching = false }

        guard !Task.isCancelled else { return .unavailable }
        guard system.isTrusted else { return await reject("permission denied") }
        let context = system.context()
        guard !Task.isCancelled, system.isTrusted else { return await reject("context invalidated") }
        let (candidates, selectedIndex) = orderedRing(from: system.globalWindowCandidates(in: context))
        guard candidates.count >= 2, !Task.isCancelled, system.isTrusted else {
            return await reject("window scan unavailable")
        }

        let currentIndex = selectedIndex
            ?? system.currentCandidateIndex(in: candidates, processIdentifier: context.currentProcessIdentifier) ?? 0
        let offset = direction == .next ? 1 : -1
        let targetIndex = (currentIndex + offset + candidates.count) % candidates.count
        let target = candidates[targetIndex]
        let application = target.application
        guard system.isCurrent(context, target: application), !Task.isCancelled, system.isTrusted else {
            return await reject("window selection invalidated")
        }
        await publishPreview(candidates: candidates, selectedIndex: targetIndex)

        guard !Task.isCancelled, system.isTrusted, system.isAvailable(target) else {
            return await reject("preview target invalidated")
        }
        // Recheck and activate in one AppKit turn. The user may have changed apps while
        // the window list or preview was in flight.
        let activated = await MainActor.run { [system] in
            guard !Task.isCancelled, system.isTrusted, system.isCurrent(context, target: application) else {
                return false
            }
            system.activate(application)
            return true
        }
        guard activated, !Task.isCancelled, system.isTrusted, system.focus(candidate: target) else {
            return await reject("target focus unavailable")
        }
        guard !Task.isCancelled, system.isTrusted else { return await reject("focus invalidated") }

        activeRing = (candidates.map(\.signature), targetIndex, system.now)
        SlashVibeLog.log(
            "switched global window to pid=\(target.processIdentifier), windowNumber=\(target.windowNumber)",
            category: .hardware,
            level: .info
        )
        return .switchedWindow
    }

    private func reject(_ reason: String) async -> WindowSwitchOutcome {
        let outcome: WindowSwitchOutcome = system.isTrusted ? .unavailable : .permissionDenied
        SlashVibeLog.log("window switch: \(reason), outcome=\(outcome)", category: .hardware, level: .warning)
        activeRing = nil
        previewHideTask?.cancel()
        await previewPublisher?.hideWindowSwitchPreview()
        return outcome
    }

    private func publishPreview(candidates: [GlobalWindowCandidate], selectedIndex: Int) async {
        guard let previewPublisher else { return }
        previewHideTask?.cancel()
        // A previous hide may already have crossed the async port. Finish it
        // before showing the next selection, even if the UI was busy.
        await previewHideTask?.value
        guard !Task.isCancelled else { return }
        await previewPublisher.showWindowSwitchPreview(items: candidates.map(\.previewItem), selectedIndex: selectedIndex)
        previewHideTask = Task {
            try? await Task.sleep(for: Self.previewHideDelay)
            guard !Task.isCancelled else { return }
            await previewPublisher.hideWindowSwitchPreview()
        }
    }

    private func orderedRing(from fresh: [GlobalWindowCandidate]) -> ([GlobalWindowCandidate], Int?) {
        guard let activeRing, activeRing.updatedAt.duration(to: system.now) <= Self.ringReuseWindow else {
            return (fresh, nil)
        }
        // Preserve only order. Each turn must use the live AX handles from its own scan.
        var remaining = fresh
        var preserved: [GlobalWindowCandidate] = []
        var selection: Int?
        for (index, signature) in activeRing.order.enumerated() {
            guard let match = remaining.firstIndex(where: { $0.signature == signature }) else { continue }
            if index == activeRing.selectedIndex { selection = preserved.count }
            preserved.append(remaining.remove(at: match))
        }
        return (preserved + remaining, selection)
    }
}

struct WindowSwitchApplication: Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let localizedName: String?
    let launchDate: Date?
    let isVisible: Bool
}

struct WindowSwitchContext: Sendable {
    let frontmostProcessIdentifier: pid_t?
    let currentProcessIdentifier: pid_t?
    let applications: [WindowSwitchApplication]
}

// AX handles stay inside the switcher's synchronous operations. Only process metadata
// and preview items cross to AppKit.
protocol WindowSwitchSystem: Sendable {
    var now: ContinuousClock.Instant { get }
    var isTrusted: Bool { get }
    func context() -> WindowSwitchContext
    func isCurrent(_ context: WindowSwitchContext, target: WindowSwitchApplication) -> Bool
    @MainActor func activate(_ application: WindowSwitchApplication)
    func globalWindowCandidates(in context: WindowSwitchContext) -> [GlobalWindowCandidate]
    func currentCandidateIndex(in candidates: [GlobalWindowCandidate], processIdentifier: pid_t?) -> Int?
    func isAvailable(_ candidate: GlobalWindowCandidate) -> Bool
    func focus(candidate: GlobalWindowCandidate) -> Bool
}

private struct MacWindowSwitchSystem: WindowSwitchSystem {
    let applicationTracker: FrontmostApplicationTracker
    var now: ContinuousClock.Instant { .now }
    var isTrusted: Bool { AXIsProcessTrusted() }

    private static let directAgentBundleIdentifiers: Set<String> = ["com.openai.codex"]
    private static let directAgentNameFragments = ["codex"]
    private static let terminalBundleIdentifiers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "co.zeit.hyper"
    ]
    private static let agentTitleFragments = ["claude", "claude code", "gemini", "codex"]

    func context() -> WindowSwitchContext {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let current = frontmost.flatMap { $0.bundleIdentifier != Bundle.main.bundleIdentifier ? $0.processIdentifier : nil }
            ?? applicationTracker.lastExternalProcessIdentifier()
        let recent = applicationTracker.recentExternalApplications()
        let recentProcessIDs = Set(recent.map(\.processIdentifier))
        let remaining = NSWorkspace.shared.runningApplications.filter { application in
            application.activationPolicy == .regular && !application.isTerminated && !application.isHidden &&
                application.bundleIdentifier != Bundle.main.bundleIdentifier &&
                !recentProcessIDs.contains(application.processIdentifier)
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        let applications = (recent + remaining).map { application in
            WindowSwitchApplication(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: application.bundleIdentifier,
                localizedName: application.localizedName,
                launchDate: application.launchDate,
                isVisible: application.activationPolicy == .regular && !application.isHidden
            )
        }
        return WindowSwitchContext(
            frontmostProcessIdentifier: frontmost?.processIdentifier,
            currentProcessIdentifier: current,
            applications: applications
        )
    }

    func isCurrent(_ context: WindowSwitchContext, target: WindowSwitchApplication) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == context.frontmostProcessIdentifier,
              let app = NSRunningApplication(processIdentifier: target.processIdentifier),
              !app.isTerminated, app.bundleIdentifier == target.bundleIdentifier, app.launchDate == target.launchDate else {
            return false
        }
        return true
    }

    @MainActor
    func activate(_ application: WindowSwitchApplication) {
        _ = applicationTracker.activate(processIdentifier: application.processIdentifier)
    }

    private func availableWindows(in applicationElement: AXUIElement) -> [AXUIElement] {
        guard let windows = arrayAttribute(kAXWindowsAttribute as CFString, from: applicationElement) else {
            return []
        }

        return windows.filter(isEligibleWindow(_:))
    }

    private func focusedWindow(in applicationElement: AXUIElement) -> AXUIElement? {
        elementAttribute(kAXFocusedWindowAttribute as CFString, from: applicationElement) ??
            elementAttribute(kAXMainWindowAttribute as CFString, from: applicationElement)
    }

    func isAvailable(_ candidate: GlobalWindowCandidate) -> Bool {
        if let window = candidate.window {
            guard isEligibleWindow(window), let bounds = frame(of: window),
                  bounds.width >= 140, bounds.height >= 100 else { return false }
            return isAgentWindow(application: candidate.application,
                                 windowTitle: stringAttribute(kAXTitleAttribute as CFString, from: window),
                                 ownerName: candidate.application.localizedName)
        }
        guard let id = CGWindowID(exactly: candidate.windowNumber), id != kCGNullWindowID,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] else {
            return false
        }
        return info.first?[kCGWindowOwnerPID as String] as? pid_t == candidate.processIdentifier
    }

    func focus(candidate: GlobalWindowCandidate) -> Bool {
        let applicationElement = AXUIElementCreateApplication(candidate.processIdentifier)
        let target = candidate.window ?? matchingWindow(for: candidate, in: availableWindows(in: applicationElement))
            ?? focusedWindow(in: applicationElement)
        guard let target, candidate.window != nil || isAvailable(candidate), !Task.isCancelled, isTrusted else {
            return false
        }

        let windowFocused = focus(window: target, in: applicationElement)
        let inputFocused = focusPreferredInput(in: applicationElement, window: target)
        SlashVibeLog.log(
            "post-switch input focus pid=\(candidate.processIdentifier), windowFocused=\(windowFocused), inputFocused=\(inputFocused)",
            category: .hardware,
            level: .debug
        )
        return windowFocused || inputFocused
    }

    private func focus(window: AXUIElement, in applicationElement: AXUIElement) -> Bool {
        let raiseStatus = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let appFocusedStatus = AXUIElementSetAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            window
        )
        let appMainStatus = AXUIElementSetAttributeValue(
            applicationElement,
            kAXMainWindowAttribute as CFString,
            window
        )
        let windowMainStatus = AXUIElementSetAttributeValue(
            window,
            kAXMainAttribute as CFString,
            kCFBooleanTrue
        )
        let windowFocusedStatus = AXUIElementSetAttributeValue(
            window,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        )

        return raiseStatus == .success ||
            appFocusedStatus == .success ||
            appMainStatus == .success ||
            windowMainStatus == .success ||
            windowFocusedStatus == .success
    }

    private func focusPreferredInput(in applicationElement: AXUIElement, window: AXUIElement) -> Bool {
        func hasEditableFocus() -> Bool {
            guard let element = elementAttribute(kAXFocusedUIElementAttribute as CFString, from: applicationElement) else {
                return false
            }
            return isEditableInput(element)
        }
        guard !Task.isCancelled, isTrusted else { return false }
        if hasEditableFocus() { return true }
        guard let candidate = firstEditableDescendant(of: window) else {
            SlashVibeLog.log(
                "no editable descendant found in switched window",
                category: .hardware,
                level: .warning
            )
            return false
        }

        // A user can select a field or switch windows while the AX tree is being read.
        if hasEditableFocus() { return true }
        guard !Task.isCancelled, isTrusted,
              let current = focusedWindow(in: applicationElement), CFEqual(current, window),
              boolAttribute(kAXFrontmostAttribute as CFString, from: applicationElement) == true else {
            return false
        }
        let focusedStatus = AXUIElementSetAttributeValue(
            candidate,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        )
        let appFocusedStatus = AXUIElementSetAttributeValue(
            applicationElement,
            kAXFocusedUIElementAttribute as CFString,
            candidate
        )
        let pressStatus = AXUIElementPerformAction(candidate, kAXPressAction as CFString)
        let success =
            focusedStatus == .success ||
            appFocusedStatus == .success ||
            pressStatus == .success

        SlashVibeLog.log(
            "editable descendant focus attempt: focusedStatus=\(focusedStatus.rawValue), appFocusedStatus=\(appFocusedStatus.rawValue), pressStatus=\(pressStatus.rawValue)",
            category: .hardware,
            level: .debug
        )
        return success
    }

    func currentCandidateIndex(in candidates: [GlobalWindowCandidate], processIdentifier: pid_t?) -> Int? {
        guard let processIdentifier else { return nil }

        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        guard let currentWindow = focusedWindow(in: applicationElement) else {
            return candidates.firstIndex { $0.processIdentifier == processIdentifier }
        }

        if let index = candidates.firstIndex(where: { candidate in
            guard let window = candidate.window else { return false }
            return CFEqual(window, currentWindow)
        }) {
            return index
        }
        let title = stringAttribute(kAXTitleAttribute as CFString, from: currentWindow)
        let bounds = frame(of: currentWindow)
        return candidates.firstIndex {
            $0.processIdentifier == processIdentifier && $0.matches(title: title, frame: bounds)
        } ?? candidates.firstIndex { $0.processIdentifier == processIdentifier }
    }

    private func matchingWindow(
        for candidate: GlobalWindowCandidate,
        in windows: [AXUIElement]
    ) -> AXUIElement? {
        windows.first { window in
            candidate.matches(
                title: stringAttribute(kAXTitleAttribute as CFString, from: window),
                frame: frame(of: window)
            )
        } ?? windows.first
    }

    private func firstEditableDescendant(of root: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var visited: Set<UInt> = []

        var cursor = 0
        while cursor < queue.count, !Task.isCancelled {
            let current = queue[cursor]
            cursor += 1
            guard visited.insert(CFHash(current)).inserted else { continue }

            if isEditableInput(current) {
                return current
            }

            if let children = arrayAttribute(kAXChildrenAttribute as CFString, from: current) {
                queue.append(contentsOf: children)
            }
        }

        return nil
    }

    private func isEditableInput(_ element: AXUIElement) -> Bool {
        if boolAttribute(kAXEnabledAttribute as CFString, from: element) == false {
            return false
        }

        let role = stringAttribute(kAXRoleAttribute as CFString, from: element) ?? ""
        let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: element) ?? ""
        let editable = boolAttribute("AXEditable" as CFString, from: element) ?? false

        if editable {
            return true
        }

        let acceptedRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            "AXSearchField",
            kAXComboBoxRole as String
        ]

        if acceptedRoles.contains(role) {
            return true
        }

        if role == kAXGroupRole as String && subrole.lowercased().contains("text") {
            return true
        }

        return false
    }

    private func isEligibleWindow(_ window: AXUIElement) -> Bool {
        if let role = stringAttribute(kAXRoleAttribute as CFString, from: window),
           role != kAXWindowRole as String {
            return false
        }

        if boolAttribute(kAXMinimizedAttribute as CFString, from: window) == true {
            return false
        }

        return true
    }

    func globalWindowCandidates(in context: WindowSwitchContext) -> [GlobalWindowCandidate] {
        let axCandidates = axWindowCandidates(in: context.applications)
        if axCandidates.count >= 2 { return axCandidates }
        let cgCandidates = cgWindowCandidates(in: context.applications)
        SlashVibeLog.log(
            "cg candidates=\(cgCandidates.count), ax candidates=\(axCandidates.count)",
            category: .hardware,
            level: .debug
        )
        return cgCandidates.isEmpty ? axCandidates : cgCandidates
    }

    private func cgWindowCandidates(in applications: [WindowSwitchApplication]) -> [GlobalWindowCandidate] {
        guard
            let infoList = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return []
        }

        return infoList.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else {
                return nil
            }

            guard let processIdentifier = info[kCGWindowOwnerPID as String] as? pid_t else {
                return nil
            }

            if processIdentifier == getpid() {
                return nil
            }

            guard let application = applications.first(where: { $0.processIdentifier == processIdentifier }),
                  application.isVisible else {
                return nil
            }

            let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) ?? .zero
            guard bounds.width >= 140, bounds.height >= 100 else {
                return nil
            }

            let ownerName = info[kCGWindowOwnerName as String] as? String
            if ownerName == "Window Server" || ownerName == "Dock" {
                return nil
            }

            let windowNumber = info[kCGWindowNumber as String] as? Int ?? 0
            let title = (info[kCGWindowName as String] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard isAgentWindow(
                application: application,
                windowTitle: title,
                ownerName: ownerName
            ) else {
                return nil
            }

            return GlobalWindowCandidate(
                application: application,
                window: nil,
                windowNumber: windowNumber,
                title: title?.isEmpty == true ? nil : title,
                frame: bounds
            )
        }
    }

    private func axWindowCandidates(in applications: [WindowSwitchApplication]) -> [GlobalWindowCandidate] {
        applications.filter(isRelevantAgentApplication).flatMap { application -> [GlobalWindowCandidate] in
            guard !Task.isCancelled, isTrusted else { return [] }
            let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
            let windows = availableWindows(in: applicationElement)

            return windows.compactMap { window -> GlobalWindowCandidate? in
                guard let frame = frame(of: window), frame.width >= 140, frame.height >= 100 else {
                    return nil
                }

                let title = stringAttribute(kAXTitleAttribute as CFString, from: window)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard isAgentWindow(
                    application: application,
                    windowTitle: title,
                    ownerName: application.localizedName
                ) else {
                    return nil
                }

                return GlobalWindowCandidate(
                    application: application,
                    window: window,
                    windowNumber: 0,
                    title: title?.isEmpty == true ? nil : title,
                    frame: frame
                )
            }
        }
    }

    private func isRelevantAgentApplication(_ application: WindowSwitchApplication) -> Bool {
        if let bundleIdentifier = application.bundleIdentifier,
           Self.directAgentBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }

        if let bundleIdentifier = application.bundleIdentifier,
           Self.terminalBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }

        let normalizedName = normalized(application.localizedName)
        return Self.directAgentNameFragments.contains { normalizedName.contains($0) }
    }

    private func isAgentWindow(
        application: WindowSwitchApplication,
        windowTitle: String?,
        ownerName: String?
    ) -> Bool {
        let bundleIdentifier = application.bundleIdentifier ?? ""
        let normalizedTitle = normalized(windowTitle)
        let normalizedOwnerName = normalized(ownerName)
        let normalizedAppName = normalized(application.localizedName)

        if Self.directAgentBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }

        if Self.directAgentNameFragments.contains(where: { normalizedAppName.contains($0) || normalizedOwnerName.contains($0) }) {
            return true
        }

        if Self.terminalBundleIdentifiers.contains(bundleIdentifier) {
            return Self.agentTitleFragments.contains { normalizedTitle.contains($0) }
        }

        return false
    }

    private func normalized(_ value: String?) -> String {
        value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    private func elementAttribute(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func arrayAttribute(_ attribute: CFString, from element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success else { return nil }
        return value as? [AXUIElement]
    }

    private func stringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success else { return nil }
        return value as? String
    }

    private func boolAttribute(_ attribute: CFString, from element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success else { return nil }
        return (value as? Bool)
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard
            let positionValue = valueAttribute(kAXPositionAttribute as CFString, from: element),
            let sizeValue = valueAttribute(kAXSizeAttribute as CFString, from: element)
        else {
            return nil
        }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetType(positionValue) == .cgPoint else { return nil }
        guard AXValueGetType(sizeValue) == .cgSize else { return nil }
        guard AXValueGetValue(positionValue, .cgPoint, &position) else { return nil }
        guard AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }

        return CGRect(origin: position, size: size)
    }

    private func valueAttribute(_ attribute: CFString, from element: AXUIElement) -> AXValue? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }
}

struct GlobalWindowCandidate {
    let application: WindowSwitchApplication
    let window: AXUIElement?
    var processIdentifier: pid_t { application.processIdentifier }
    let windowNumber: Int
    let title: String?
    let frame: CGRect

    var previewItem: WindowSwitchPreviewItem {
        let name = application.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let appName = name.isEmpty ? "App" : name
        return WindowSwitchPreviewItem(
            id: signature,
            processIdentifier: processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            appName: appName,
            title: title ?? appName
        )
    }

    var signature: String {
        let titlePart = title ?? ""
        let roundedX = Int(frame.origin.x.rounded())
        let roundedY = Int(frame.origin.y.rounded())
        let roundedWidth = Int(frame.width.rounded())
        let roundedHeight = Int(frame.height.rounded())
        return "\(processIdentifier)|\(windowNumber)|\(titlePart)|\(roundedX),\(roundedY),\(roundedWidth),\(roundedHeight)"
    }

    func matches(title otherTitle: String?, frame otherFrame: CGRect?) -> Bool {
        matches(title: otherTitle) || matches(frame: otherFrame)
    }

    func matches(title otherTitle: String?) -> Bool {
        guard let title, let otherTitle else { return false }
        return title == otherTitle
    }

    func matches(frame otherFrame: CGRect?) -> Bool {
        guard let otherFrame else { return false }

        let originDelta = hypot(frame.origin.x - otherFrame.origin.x, frame.origin.y - otherFrame.origin.y)
        let widthDelta = abs(frame.width - otherFrame.width)
        let heightDelta = abs(frame.height - otherFrame.height)

        return originDelta <= 12 && widthDelta <= 16 && heightDelta <= 16
    }
}
