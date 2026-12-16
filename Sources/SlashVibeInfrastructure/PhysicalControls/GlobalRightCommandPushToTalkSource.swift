@preconcurrency import ApplicationServices
import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

public final class GlobalRightCommandPushToTalkSource: PhysicalControlEventSource, @unchecked Sendable {
    public let events: AsyncStream<PhysicalControlEvent>

    private let continuation: AsyncStream<PhysicalControlEvent>.Continuation
    private let stateQueue = DispatchQueue(label: "com.startup.speechbar.right-command")

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let installRetry = CGEventTapInstallRetry()
    private var isRightCommandDown = false
    private var isLeftCommandDown = false
    private(set) var isRecordingToggledOn = false
    /// While a shortcut is being recorded, a right Command press is the key being recorded, not a dictation toggle.
    private var isPaused = false

    private static let rightCommandKeyCode: CGKeyCode = 54
    private static let leftCommandKeyCode: CGKeyCode = 55

    public init() {
        var capturedContinuation: AsyncStream<PhysicalControlEvent>.Continuation?
        self.events = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation!
    }

    /// Install the event tap. init stays side-effect free, and this is called only when startup gate activation occurs; when Accessibility permission has not been obtained it retries every 2s.
    public func activate() {
        installEventTapIfPossible()
    }

    /// Right Command presses are still tracked while paused, so the key's up and down state stays right when it resumes.
    public func setPaused(_ paused: Bool) {
        stateQueue.sync { isPaused = paused }
    }

    /// Remove the event tap and stop retrying (sign-out / gate deactivation).
    public func deactivate() {
        cancelInstallRetry()

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }

        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
            self.eventTap = nil
        }

        stateQueue.sync {
            isRightCommandDown = false
            isLeftCommandDown = false
            isRecordingToggledOn = false
        }
    }

    deinit {
        installRetry.cancel()

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
    }

    private func installEventTapIfPossible() {
        guard eventTap == nil else {
            cancelInstallRetry()
            return
        }

        guard AXIsProcessTrusted() else {
            scheduleInstallRetry()
            return
        }

        let mask = 1 << CGEventType.flagsChanged.rawValue

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: Self.eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            SlashVibeLog.log("failed to create right-command event tap", category: .hardware, level: .error)
            scheduleInstallRetry()
            return
        }

        self.eventTap = eventTap

        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        self.runLoopSource = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        cancelInstallRetry()
    }

    private func scheduleInstallRetry() {
        installRetry.schedule { [weak self] in self?.installEventTapIfPossible() }
    }

    private func cancelInstallRetry() {
        installRetry.cancel()
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }

        let source = Unmanaged<GlobalRightCommandPushToTalkSource>
            .fromOpaque(userInfo)
            .takeUnretainedValue()

        return source.handleEventTap(type: type, event: event)
    }

    func handleEventTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == SyntheticInputMarker.value {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        if keyCode == Self.leftCommandKeyCode {
            let isCommandDown = event.flags.contains(.maskCommand)
            stateQueue.sync(execute: {
                isLeftCommandDown = isCommandDown
            })
            return Unmanaged.passUnretained(event)
        }

        guard keyCode == Self.rightCommandKeyCode else {
            return Unmanaged.passUnretained(event)
        }

        let disallowedFlags = event.flags.intersection([
            .maskControl,
            .maskAlternate,
            .maskShift,
            .maskSecondaryFn
        ])
        if !disallowedFlags.isEmpty {
            return Unmanaged.passUnretained(event)
        }

        let rightCommandIsDown = event.flags.contains(.maskCommand)

        stateQueue.sync(execute: {
            if rightCommandIsDown {
                guard !isLeftCommandDown else { return }
                guard !isRightCommandDown else { return }

                isRightCommandDown = true
                guard !isPaused else {
                    SlashVibeLog.log("right command press ignored: recording a shortcut", category: .hardware)
                    return
                }
                isRecordingToggledOn.toggle()
                let eventKind: PhysicalControlEventKind = isRecordingToggledOn
                    ? .pushToTalkPressed
                    : .pushToTalkReleased
                SlashVibeLog.log(
                    "right command toggle -> \(isRecordingToggledOn ? "start" : "stop"), flags=\(event.flags.rawValue)",
                    category: .hardware
                )
                continuation.yield(PhysicalControlEvent(source: .globalRightCommandKey, kind: eventKind))
            } else {
                isRightCommandDown = false
            }
        })

        return Unmanaged.passUnretained(event)
    }
}
