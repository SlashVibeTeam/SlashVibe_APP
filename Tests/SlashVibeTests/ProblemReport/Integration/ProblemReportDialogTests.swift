import AppKit
import os
import SlashVibeApplication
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

/// Never answers: the report stays on its way.
private struct SilentUploader: ProblemReportUploadPort {
    func upload(_: ProblemReport) async throws -> String {
        for await _ in AsyncStream<Never>.makeStream().stream {}
        throw CancellationError()
    }
}

@MainActor
private final class Presentation: ObservableObject {
    @Published var isPresented = true
    var closeCount = 0
}

private struct PresentedDialog: View {
    @ObservedObject var presentation: Presentation
    let model: ProblemReportModel

    var body: some View {
        ZStack {
            if presentation.isPresented {
                ProblemReportDialog(makeModel: { model }, isSignedIn: false) { presentation.closeCount += 1 }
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
        let presentation = Presentation()
        let window = makeWindow(presentation, model(source))
        defer { window.orderOut(nil) }
        try #require(await eventuallyHolds { source.isReading })

        presentation.isPresented = false

        await eventuallyHolds("the log stops being read") { source.wasCancelled }
    }

    @Test
    func aReportOnItsWayCannotBeEditedOrClosed() async throws {
        let log = ProblemReportLog(text: "header\n", gzip: Data([1]), scope: .last24Hours)
        let model = model(ScriptedLogSource(log))
        let presentation = Presentation()
        let window = makeWindow(presentation, model)
        defer { window.orderOut(nil) }
        try #require(await eventuallyHolds { await model.canSend })
        let field = try #require(textView(in: window.contentView))
        window.makeFirstResponder(field)
        let takesTyping = await typingChanges(model, in: window)
        try #require(takesTyping)
        #expect(SVModalEscapeRouter.shared.consumes(try escape(in: window)))
        #expect(presentation.closeCount == 1)

        model.send()

        await eventuallyHolds("a key typed into the field leaves the description alone") {
            await !typingChanges(model, in: window)
        }
        // The field still has the keyboard: the keys reach it and are refused.
        #expect(window.firstResponder === field)
        #expect(SVModalEscapeRouter.shared.consumes(try escape(in: window)))
        #expect(presentation.closeCount == 1)
        model.close()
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
        ProblemReportModel(environment: environment, logSource: source, uploader: SilentUploader())
    }

    private func makeWindow(_ presentation: Presentation, _ model: ProblemReportModel) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.canvas),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PresentedDialog(presentation: presentation, model: model)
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
