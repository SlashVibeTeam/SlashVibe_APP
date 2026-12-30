import AppKit
import os
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SwiftUI
import Testing
@testable import SlashVibeApp

private let environment = ProblemReportEnvironment(
    appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: nil)

/// Returns a log at once, or keeps reading until it is cancelled.
private final class ScriptedLogSource: ProblemReportLogSource {
    private let log: ProblemReportLog?
    private let state = OSAllocatedUnfairLock(initialState: (reading: false, cancelled: false))

    init(_ log: ProblemReportLog?) {
        self.log = log
    }

    var isReading: Bool { state.withLock { $0.reading } }
    var wasCancelled: Bool { state.withLock { $0.cancelled } }

    func snapshot(_: ProblemReportEnvironment) async throws -> ProblemReportLog {
        state.withLock { $0.reading = true }
        if let log { return log }
        for await _ in AsyncStream<Never>.makeStream().stream {}
        state.withLock { $0.cancelled = true }
        throw CancellationError()
    }
}

/// Keeps a report on its way until the dialog receives a receipt or closes.
private struct PendingUpload: ProblemReportUploadPort {
    let receipt = AsyncStream<String>.makeStream()

    func upload(_: ProblemReport) async throws -> String {
        for await id in receipt.stream { return id }
        throw CancellationError()
    }
}

private struct PresentedDialog: View {
    @ObservedObject var router: ShellRouter
    let model: ProblemReportModel
    let onClose: () -> Void

    var body: some View {
        ZStack {
            if router.overlay == .problemReport {
                ProblemReportDialog(makeModel: { model }, isSignedIn: false, onClose: onClose)
            }
        }
    }
}

@Suite("Problem report dialog", .serialized)
@MainActor
struct ProblemReportDialogTests {
    private static let canvas = CGSize(width: 920, height: 620)

    @Test
    func theDialogReadsTheLogWhileItIsOpenAndStopsWhenItGoesAway() async throws {
        let source = ScriptedLogSource(nil)
        let router = ShellRouter()
        let window = makeWindow(router, model(source), onClose: router.dismiss)
        defer { window.orderOut(nil) }
        try #require(await eventuallyHolds { source.isReading })

        router.dismiss()

        await eventuallyHolds("the log stops being read") { source.wasCancelled }
    }

    @Test
    func aReportOnItsWayCannotBeEditedOrClosed() async throws {
        let log = ProblemReportLog(text: "header\n", gzip: Data([1]), scope: .last24Hours)
        let model = model(ScriptedLogSource(log))
        var closeCount = 0
        let window = makeWindow(ShellRouter(), model) { closeCount += 1 }
        defer { window.orderOut(nil) }
        try #require(await eventuallyHolds { await model.canSend })
        let field = try #require(textView(in: window.contentView))
        window.makeFirstResponder(field)
        let takesTyping = await typingChanges(model, in: window)
        try #require(takesTyping)
        #expect(SVModalEscapeRouter.shared.consumes(try escape(in: window)))
        #expect(closeCount == 1)

        model.send()

        await eventuallyHolds("a key typed into the field leaves the description alone") {
            await !typingChanges(model, in: window)
        }
        // The field still has the keyboard: the keys reach it and are refused.
        #expect(window.firstResponder === field)
        #expect(SVModalEscapeRouter.shared.consumes(try escape(in: window)))
        #expect(closeCount == 1)
        model.close()
    }

    @Test(.bug(id: "problem-report-sign-in-result"), arguments: [false, true])
    func aBrowserSignInResultWaitsUntilTheUserClosesTheReport(sending: Bool) async throws {
        let log = ProblemReportLog(text: "header\n", gzip: Data([1]), scope: .last24Hours)
        let upload = PendingUpload()
        let model = ProblemReportModel(environment: environment, logSource: ScriptedLogSource(log), uploader: upload)
        let router = ShellRouter()
        let window = makeWindow(router, model, onClose: router.dismiss)
        defer { window.orderOut(nil); model.close() }
        try #require(await eventuallyHolds { await model.canSend })
        model.userDescription = "Keep this draft"
        if sending { model.send() }

        // The request delivered by AppShellView when the browser returns outside Settings.
        router.present(.accountMenu)

        try #require(router.overlay == .problemReport)
        #expect(model.userDescription == "Keep this draft")
        if sending {
            try #require(model.sendState == .sending)
            upload.receipt.continuation.yield("SV-42")
            try #require(await eventuallyHolds { await model.sendState == .sent(reportID: "SV-42") })
        }
        #expect(router.overlay == .problemReport)
        router.dismiss()
        #expect(router.overlay == .accountMenu)
        router.dismiss()
        #expect(router.overlay == nil)
    }

    @Test(.bug(id: "problem-report-menu-navigation", "Opening Settings interrupted a draft or an upload"),
          arguments: [false, true], [false, true])
    func settingsWaitsForTheReportAndAnySignInResult(sending: Bool, signIn: Bool) async throws {
        let log = ProblemReportLog(text: "header\n", gzip: Data([1]), scope: .last24Hours)
        let upload = PendingUpload()
        let model = ProblemReportModel(environment: environment, logSource: ScriptedLogSource(log), uploader: upload)
        let router = ShellRouter()
        let window = makeWindow(router, model, onClose: router.dismiss)
        defer { window.orderOut(nil); model.close() }
        try #require(await eventuallyHolds { await model.canSend })
        model.userDescription = "Keep this draft"
        if sending { model.send() }
        if signIn { router.present(.accountMenu) }

        let menu = AppMenuNavigation()
        var visits: [SettingsChapter] = []
        func apply() {
            router.applyMenuNavigation(menu, showPage: { _ in Issue.record("Unexpected page") },
                                       showSettings: { visits.append($0) })
        }
        menu.destination = .settings(.about)
        apply()
        try #require(router.overlay == .problemReport)
        #expect(visits.isEmpty)
        #expect(model.userDescription == "Keep this draft")
        if sending {
            upload.receipt.continuation.yield("SV-42")
            try #require(await eventuallyHolds { await model.sendState == .sent(reportID: "SV-42") })
        }
        router.dismiss()
        if signIn {
            #expect(router.overlay == .accountMenu)
            #expect(visits.isEmpty)
            router.dismiss()
        }
        apply()
        apply()
        #expect(visits == [.about])
        #expect(router.overlay == nil)
    }

    @Test
    func theWaitTheUserIsToldNeverEndsBeforeTheBackends() {
        #expect(ProblemReportDialog.waitMinutes(seconds: 0) == 1)
        #expect(ProblemReportDialog.waitMinutes(seconds: 60) == 1)
        #expect(ProblemReportDialog.waitMinutes(seconds: 61) == 2)
        #expect(ProblemReportDialog.waitMinutes(seconds: 3600) == 60)
    }

    @Test
    func aZeroWaitIsNotToldAsMinutes() {
        #expect(ProblemReportDialog.message(for: .rateLimited(retryAfterSeconds: 0))
            == ProblemReportDialog.message(for: .rateLimited(retryAfterSeconds: nil)))
    }

    private func model(_ source: ScriptedLogSource) -> ProblemReportModel {
        ProblemReportModel(environment: environment, logSource: source, uploader: PendingUpload())
    }

    private func makeWindow(_ router: ShellRouter, _ model: ProblemReportModel, onClose: @escaping () -> Void) -> NSWindow {
        router.present(.problemReport)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.canvas),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PresentedDialog(router: router, model: model, onClose: onClose)
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .appLockedAppearance())
        window.orderFrontRegardless()
        return window
    }

    private func textView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let textView = view as? NSTextView { return textView }
        return view.subviews.lazy.compactMap { textView(in: $0) }.first
    }

    /// Types one character into whatever has the keyboard, and says whether the description took it.
    private func typingChanges(_ model: ProblemReportModel, in window: NSWindow) async -> Bool {
        let before = model.userDescription
        if let typed = keyDown("a", code: 0, in: window) { window.firstResponder?.keyDown(with: typed) }
        try? await Task.sleep(for: .milliseconds(50))
        return model.userDescription != before
    }

    private func escape(in window: NSWindow) throws -> NSEvent {
        try #require(keyDown("\u{1b}", code: SVModalEscapeRouter.escapeKeyCode, in: window))
    }

    private func keyDown(_ characters: String, code: UInt16, in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }
}
