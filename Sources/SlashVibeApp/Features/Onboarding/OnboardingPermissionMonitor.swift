import AVFoundation
import AppKit
import Combine
import Foundation
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

enum OnboardingPermissionState {
    case granted
    case denied
    case undetermined
}

/// Only a confirmed grant can mark the permission enabled. A failed check
/// can preserve a useful restart action without asserting current access.
enum ScreenRecordingAccess: Equatable {
    case denied
    case granted
    case unverified(previouslyGranted: Bool)

    var previouslyGranted: Bool {
        switch self {
        case .granted: true
        case .denied: false
        case .unverified(let granted): granted
        }
    }

    var recoveryHint: String? {
        switch self {
        case .unverified(true): CreatorCopy.restartToCheckScreen
        case .unverified(false): CreatorCopy.checkScreenSettings
        case .granted, .denied: nil
        }
    }
}

/// Permission evidence survives switching pages. Only the visible page polls.
@MainActor
final class OnboardingPermissionMonitor: ObservableObject {
    @Published private(set) var microphone: OnboardingPermissionState = .undetermined
    @Published private(set) var accessibilityGranted: Bool
    @Published private(set) var screenRecording: ScreenRecordingAccess

    private var pollingOwner: UUID?
    private var pollingCancellable: AnyCancellable?
    private var microphoneRequestPending = false
    private let accessibilityCheck: () -> Bool
    private let screenRecordingCheck: () -> Bool
    private let freshScreenRecordingCheck: () async throws -> Bool
    private var freshScreenRecording: ScreenRecordingAccess = .denied
    @Published private var screenRefreshTask: Task<Void, Never>?
    var isCheckingScreenRecording: Bool { screenRefreshTask != nil }
    private var returnToAppCancellable: AnyCancellable?
    private var windowCloseCancellable: AnyCancellable?
    private weak var permissionWindow: NSWindow?
    private var previousWindowLevel: NSWindow.Level?
    private var permissionReturnPending = false
    private let settingsGuide = OnboardingSettingsGuide()
    private let openSettingsPane: (URL) -> Void

    init(
        openSettingsPane: @escaping (URL) -> Void = { pane in
            if !NSWorkspace.shared.open(pane) {
                SlashVibeLog.log("Could not open System Settings: \(pane.absoluteString)", category: .ui, level: .error)
            }
        },
        accessibilityCheck: @escaping () -> Bool = { AccessibilityPermissionManager.isTrusted() },
        screenRecordingCheck: @escaping () -> Bool = { ScreenRecordingPermissionManager.preflight() },
        freshScreenRecordingCheck: @escaping () async throws -> Bool = {
            guard let executableURL = Bundle.main.executableURL else {
                preconditionFailure("Permission probe requires the packaged app executable")
            }
            return try await ScreenRecordingPermissionManager.freshPreflight(executableURL: executableURL)
        }
    ) {
        self.openSettingsPane = openSettingsPane
        self.accessibilityCheck = accessibilityCheck
        self.accessibilityGranted = accessibilityCheck()
        self.screenRecordingCheck = screenRecordingCheck
        self.screenRecording = screenRecordingCheck() ? .granted : .denied
        self.freshScreenRecordingCheck = freshScreenRecordingCheck
    }

    /// Already granted at cold start does not trigger; reports only this process's first false → true.
    func observeAccessibilityGrant(_ onGranted: @escaping () -> Void) -> AnyCancellable {
        $accessibilityGranted.removeDuplicates().dropFirst().filter { $0 }.prefix(1)
            .sink { _ in onGranted() }
    }

    func startPolling(owner: UUID) {
        if let pollingOwner { stopPolling(owner: pollingOwner) }
        pollingOwner = owner
        poll()
        scheduleFreshScreenRecordingCheck()
        returnToAppCancellable = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.restoreRequestedWindowOnReturn()
                // A check started before the user visited System Settings cannot settle the return.
                self?.cancelScreenRecordingCheck()
                self?.poll()
                self?.scheduleFreshScreenRecordingCheck()
            }
        // A closed window can keep its page alive, so the page never stops polling.
        windowCloseCancellable = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .sink { [weak self] notification in
                // Panels are companions of a page, not the window that holds it.
                guard let window = notification.object as? NSWindow, !(window is NSPanel),
                      window.styleMask.contains(.titled) else { return }
                self?.settingsGuide.dismiss()
            }
        pollingCancellable = Timer.publish(every: 0.75, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                self.poll()
                // This process can keep a stale Screen Recording answer while the user is still in System Settings.
                // Probe per tick only behind a visible screen guide that reads denied: each probe is a child process,
                // and an unverified answer re-probed would repeat its error log.
                if self.settingsGuide.isOnScreen, self.guidedPermission == .screen, self.screenRecording == .denied {
                    self.scheduleFreshScreenRecordingCheck()
                }
            }
    }

    func stopPolling(owner: UUID) {
        // SwiftUI can mount the next page before the previous one disappears.
        guard pollingOwner == owner else { return }
        pollingOwner = nil
        settingsGuide.dismiss()
        pollingCancellable?.cancel()
        pollingCancellable = nil
        permissionReturnPending = false
        returnToAppCancellable?.cancel()
        returnToAppCancellable = nil
        windowCloseCancellable?.cancel()
        windowCloseCancellable = nil
        cancelScreenRecordingCheck()
        if let window = permissionWindow, let previousWindowLevel, window.level != previousWindowLevel {
            window.level = previousWindowLevel
        }
        permissionWindow = nil
        previousWindowLevel = nil
    }

    func poll() {
        let microphone = currentMicrophoneState()
        let accessibility = accessibilityCheck()
        let processGranted = screenRecordingCheck()
        if processGranted { freshScreenRecording = .denied }
        let access = processGranted ? .granted : freshScreenRecording
        if self.microphone != microphone { self.microphone = microphone }
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        if screenRecording != access { screenRecording = access }
        if let guidedPermission, isGranted(guidedPermission) { settingsGuide.dismiss() }
    }

    func isGranted(_ permission: OnboardingSettingsGuide.Permission) -> Bool {
        switch permission {
        case .accessibility: accessibilityGranted
        case .screen: screenRecording == .granted
        case .microphone: microphone == .granted
        }
    }

    /// The permission the settings guide is showing; nil while there is no guide.
    var guidedPermission: OnboardingSettingsGuide.Permission? { settingsGuide.permission }

    /// For a page that switches content without disappearing, so that `stopPolling` does not run.
    func dismissSettingsGuide() {
        settingsGuide.dismiss()
    }

    func refreshScreenRecordingGrant() async {
        for attempt in 1...2 {
            guard !Task.isCancelled else { return }
            if screenRecordingCheck() {
                poll()
                return
            }
            do {
                let granted = try await freshScreenRecordingCheck()
                guard !Task.isCancelled else { return }
                freshScreenRecording = granted ? .granted : .denied
                poll()
                return
            } catch {
                guard !Task.isCancelled else { return }
                SlashVibeLog.log("screen permission check \(attempt) failed: \(error)", category: .ui, level: .error)
            }
        }
        freshScreenRecording = .unverified(previouslyGranted: screenRecording.previouslyGranted)
        poll()
    }

    private func cancelScreenRecordingCheck() {
        guard let screenRefreshTask else { return }
        screenRefreshTask.cancel()
        self.screenRefreshTask = nil
    }

    private func scheduleFreshScreenRecordingCheck() {
        guard screenRefreshTask == nil, !screenRecordingCheck() else { return }
        screenRefreshTask = Task { [weak self] in
            await self?.refreshScreenRecordingGrant()
            if !Task.isCancelled { self?.screenRefreshTask = nil }
        }
    }

    /// Keep the normal level before System Settings takes focus, to avoid going up then down during the AX authorization round trip.
    static func preparePermissionRequestWindow(_ window: NSWindow?) {
        updatePermissionWindowLevel(window, applicationIsActive: NSApp.isActive)
    }

    static func updatePermissionWindowLevel(_ window: NSWindow?, applicationIsActive: Bool) {
        // Activation switching is managed by macOS for window order only, and does not fight for level through normal/floating round trips.
        guard let window, window.level != .normal else { return }
        window.level = .normal
    }

    /// The system dialog manages focus itself; the main window must not go floating then normal, which would cause a visible sink.
    static func prepareMicrophoneRequestWindow(_ window: NSWindow?) {
        preparePermissionRequestWindow(window)
    }

    static func restorePermissionWindowAfterDialog(window: NSWindow? = nil, applicationIsActive: Bool = NSApp.isActive) {
        let target = window
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
            ?? NSApp.mainWindow
            ?? NSApp.keyWindow
        updatePermissionWindowLevel(target, applicationIsActive: applicationIsActive)
        // macOS owns focus restoration. Ordering here races System Settings' closing transition.
    }

    /// Only an explicitly requested permission arms this one-shot window restoration.
    /// Activation by the user is respected; no global timer or app activation is used.
    func restoreRequestedWindowOnReturn(applicationIsActive: Bool = NSApp.isActive) {
        guard permissionReturnPending, applicationIsActive else { return }
        permissionReturnPending = false
        Self.restorePermissionWindowAfterDialog(window: permissionWindow, applicationIsActive: true)
    }

    func preparePermissionRequest(window suppliedWindow: NSWindow? = nil) {
        let window = suppliedWindow ?? permissionWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
        guard let window else { return }
        if permissionWindow == nil {
            permissionWindow = window
            previousWindowLevel = window.level
        }
        Self.preparePermissionRequestWindow(window)
        permissionReturnPending = true
    }

    /// Unlike a trip to Settings, the microphone prompt ends back in this exact window.
    /// Restore once from its completion callback; never elevate the window or poll for focus.
    static func finishMicrophoneRequest(window: NSWindow?, activate: () -> Void = { NSApp.activate(ignoringOtherApps: true) }) {
        guard let window, window.isVisible, !window.isMiniaturized else { return }
        guard !window.isKeyWindow else { return }
        activate()
        window.makeKeyAndOrderFront(nil)
    }

    func requestMicrophone() {
        guard !microphoneRequestPending else { return }
        guard currentMicrophoneState() == .undetermined else {
            poll()
            if microphone == .denied { openSystemSettings(for: .microphone) }
            return
        }
        preparePermissionRequest()
        Self.prepareMicrophoneRequestWindow(permissionWindow)
        microphoneRequestPending = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.poll()
                self.microphoneRequestPending = false
                self.permissionReturnPending = false
                Self.finishMicrophoneRequest(window: self.permissionWindow)
            }
        }
    }

    /// The grant only updates the page. The user decides when to restart.
    func requestScreenRecording() {
        showSettingsGuide(for: .screen)
        preparePermissionRequest()
        ScreenRecordingPermissionManager.request()
        poll()
    }

    /// Show the system Accessibility authorization window (first time); after a denial the only path is System Settings.
    func requestAccessibility() {
        showSettingsGuide(for: .accessibility)
        preparePermissionRequest()
        _ = AccessibilityPermissionManager.requestTrustIfNeeded()
        poll()
    }

    func openSystemSettings(for permission: OnboardingSettingsGuide.Permission) {
        showSettingsGuide(for: permission)
        preparePermissionRequest()
        openSettingsPane(permission.settingsPane)
    }

    /// A granted permission gets no guide. Polls first: the published state can be a timer tick old.
    private func showSettingsGuide(for permission: OnboardingSettingsGuide.Permission) {
        poll()
        if !isGranted(permission) { settingsGuide.show(permission) }
    }

    private func currentMicrophoneState() -> OnboardingPermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .granted
        case .notDetermined:
            return .undetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .undetermined
        }
    }
}
