import AppKit
import ApplicationServices
import Foundation
import SlashVibeDeviceProtocols

/// Finds the composers of one Claude session. The history is not entered: a long one would exhaust the search limits,
/// and its editable code blocks would make the composer ambiguous.
struct ClaudeComposerSearch {
    let attribute: (AXUIElement, String) -> CFTypeRef?
    let frame: (AXUIElement) -> CGRect?
    let valueIsSettable: (AXUIElement) -> Bool

    /// nil when the search stopped at a limit, so a partial result is never taken for the whole window.
    func composers(in window: AXUIElement, guiSessionID: String) -> [AXUIElement]? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        let windowFrame = frame(window)
        var stack: [(AXUIElement, Bool, CGRect?)] = [(window, false, nil)]
        var visited: [AXUIElement] = []
        var composers: [AXUIElement] = []
        while let (node, inSession, parentBody) = stack.popLast() {
            guard !Task.isCancelled, ContinuousClock.now < deadline, visited.count < 1600 else { return nil }
            if visited.contains(where: { CFEqual($0, node) }) { continue }
            visited.append(node)
            if attribute(node, "AXHidden") as? Bool == true { continue }
            let role = attribute(node, kAXRoleAttribute) as? String
            var matches = inSession
            if role == "AXWebArea" {
                let rawURL = attribute(node, kAXURLAttribute)
                let url = (rawURL as? URL) ?? (rawURL as? String).flatMap(URL.init(string:))
                matches = url.map { ClaudeDesktopSessionFocus.matchesSession(contextURL: $0, guiSessionID: guiSessionID) } ?? false
                if !matches { continue }
            }
            if matches, role == kAXTextAreaRole,
               attribute(node, kAXEnabledAttribute) as? Bool != false, valueIsSettable(node) {
                composers.append(node)
            }
            if role == kAXStaticTextRole || role == kAXTextAreaRole || role == kAXTextFieldRole { continue }
            var body = parentBody
            if matches {
                let classes = attribute(node, "AXDOMClassList") as? [String] ?? []
                if classes.contains(ClaudeConversationHistory.bodyClass), let bounds = frame(node) {
                    body = windowFrame.map { bounds.intersection($0) } ?? bounds
                }
                if let body, let bounds = frame(node),
                   ClaudeConversationHistory.isScrollContainer(classes: classes, frame: bounds, body: body) { continue }
            }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children.map { ($0, matches, body) })
            }
        }
        return composers
    }

    /// AX traversal can outlast a window switch, even within the same process.
    /// Query the foreground directly so a queued workspace notification cannot authorize focus.
    func canFocus(_ composer: AXUIElement, in window: AXUIElement, app: AXUIElement, guiSessionID: String) -> Bool {
        guard !Task.isCancelled, let contextURL = containingWebAreaURL(composer),
              ClaudeDesktopSessionFocus.acceptsComposer(
                role: attribute(composer, kAXRoleAttribute) as? String,
                enabled: attribute(composer, kAXEnabledAttribute) as? Bool,
                valueSettable: valueIsSettable(composer), contextURL: contextURL, guiSessionID: guiSessionID),
              let current = element(app, kAXFocusedWindowAttribute), CFEqual(current, window),
              attribute(app, kAXFrontmostAttribute) as? Bool == true else { return false }
        return !Task.isCancelled
    }

    func containingWebAreaURL(_ element: AXUIElement, deadline: ContinuousClock.Instant? = nil) -> URL? {
        var node = element
        for _ in 0..<32 {
            guard !Task.isCancelled, deadline.map({ ContinuousClock.now < $0 }) != false else { return nil }
            if attribute(node, kAXRoleAttribute) as? String == "AXWebArea" {
                let rawURL = attribute(node, kAXURLAttribute)
                return (rawURL as? URL) ?? (rawURL as? String).flatMap(URL.init(string:))
            }
            guard let parent = self.element(node, kAXParentAttribute) else { return nil }
            node = parent
        }
        return nil
    }

    func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}

extension ClaudeConversationSight {
    /// What the Mac shows now of the conversation the desktop app lists as `guiSessionID`.
    public static func read(guiSessionID: String) async -> ClaudeConversationSight {
        await ClaudeDesktopSessionFocus.sight(guiSessionID: guiSessionID)
    }

    /// One element each time the desktop app becomes the frontmost app, for as long as the stream is consumed. Activations
    /// that arrive while the consumer is busy count once.
    public static func claudeActivations() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let center = NSWorkspace.shared.notificationCenter
            nonisolated(unsafe) let observer = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
            ) { notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == AgentAppRunningDetector.claudeDesktopBundleIdentifier { continuation.yield() }
            }
            continuation.onTermination = { _ in NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        }
    }
}

enum ClaudeDesktopSessionFocus {
    static func matchesSession(contextURL: URL, guiSessionID: String) -> Bool {
        let sessionID = guiSessionID.hasPrefix("local_") ? guiSessionID : "local_\(guiSessionID)"
        let isClaudeContext = contextURL.scheme == "https" && contextURL.host == "claude.ai"
            || contextURL.scheme == "app" && contextURL.host == "localhost"
        return isClaudeContext && contextURL.path == "/epitaxy/\(sessionID)"
    }

    /// Whether the conversation is what the user is looking at. It only reads and never prompts for a permission; the
    /// walk to the focused page gives up after half a second.
    @concurrent
    fileprivate static func sight(guiSessionID: String) async -> ClaudeConversationSight {
        let app = NSWorkspace.shared.frontmostApplication
        return sight(
            guiSessionID: guiSessionID, login: CGSessionCopyCurrentDictionary() as? [String: Any],
            displays: try? HostDisplayPowerMonitor.readSystemState(),
            frontmostBundleID: app?.bundleIdentifier, trusted: AXIsProcessTrusted(),
            pageURL: { app.flatMap { focusedPageURL(pid: $0.processIdentifier) } })
    }

    /// In front means Claude is frontmost with its focus inside this conversation's page, on a screen that is neither
    /// locked nor asleep; a nil reading is unreadable. `pageURL` is asked only when everything else allows it.
    static func sight(
        guiSessionID: String, login: [String: Any]?, displays: HostDisplayPowerState?,
        frontmostBundleID: String?, trusted: Bool, pageURL: () -> URL?
    ) -> ClaudeConversationSight {
        guard let login else { return .notSeen(reason: "the screen lock state is unreadable") }
        // The key is there only while the screen is locked.
        if let locked = login["CGSSessionScreenIsLocked"], (locked as? Bool) != false {
            return .notSeen(reason: "the screen is locked")
        }
        guard let displays else { return .notSeen(reason: "the display power state is unreadable") }
        guard displays == .awake else { return .notSeen(reason: "the displays are asleep") }
        guard frontmostBundleID == AgentAppRunningDetector.claudeDesktopBundleIdentifier else {
            return .notSeen(reason: "Claude is not frontmost")
        }
        guard trusted else { return .notSeen(reason: "Accessibility permission is missing") }
        guard let url = pageURL() else { return .notSeen(reason: "the focused page could not be read") }
        return matchesSession(contextURL: url, guiSessionID: guiSessionID)
            ? .inFront : .notSeen(reason: "Claude shows another page")
    }

    private static func focusedPageURL(pid: pid_t) -> URL? {
        let search = composerSearch
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        guard let focused = search.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else {
            return nil
        }
        return search.containingWebAreaURL(focused, deadline: deadline)
    }

    static func acceptsComposer(role: String?, enabled: Bool?, valueSettable: Bool,
                                contextURL: URL, guiSessionID: String) -> Bool {
        role == kAXTextAreaRole && enabled != false && valueSettable
            && matchesSession(contextURL: contextURL, guiSessionID: guiSessionID)
    }

    @concurrent
    static func waitUntilReady(guiSessionID: String) async -> Bool {
        guard !Task.isCancelled, AXIsProcessTrusted(), await activateClaude() else { return false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let app = NSWorkspace.shared.frontmostApplication,
               app.bundleIdentifier == "com.anthropic.claudefordesktop" {
                let pid = app.processIdentifier
                if focusComposer(pid: pid, guiSessionID: guiSessionID) {
                    return !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                }
            }
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return false }
        }
        return false
    }

    private static func activateClaude() async -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") else {
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        guard !Task.isCancelled else { return false }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return true
        } catch {
            return false
        }
    }

    private static var composerSearch: ClaudeComposerSearch {
        ClaudeComposerSearch(
            attribute: { attribute($0, $1) },
            frame: { node in
                AXUIElementSetMessagingTimeout(node, 0.1)
                return ConversationScrollTargetResolver.frame(node)
            },
            valueIsSettable: { valueIsSettable($0) })
    }

    private static func focusComposer(pid: pid_t, guiSessionID: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        let search = composerSearch
        guard let window = search.element(app, kAXFocusedWindowAttribute) else { return false }
        if let focused = search.element(app, kAXFocusedUIElementAttribute),
           search.canFocus(focused, in: window, app: app, guiSessionID: guiSessionID) {
            return true
        }
        // The input box is not guessed by position; a search box or multiple editors must not take over session input.
        guard let composers = search.composers(in: window, guiSessionID: guiSessionID),
              composers.count == 1, let composer = composers.first else { return false }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              search.canFocus(composer, in: window, app: app, guiSessionID: guiSessionID) else { return false }
        _ = AXUIElementSetAttributeValue(composer, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard let focused = search.element(app, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(focused, composer)
    }

    private static func valueIsSettable(_ node: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(node, 0.1)
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(node, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }
}
