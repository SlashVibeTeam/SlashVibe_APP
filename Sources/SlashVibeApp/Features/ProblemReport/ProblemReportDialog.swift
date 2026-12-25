import AppKit
import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// The "Report a bug" dialog (docs/modules/App/problem-report.md, "The dialog"). It owns the model of one opening:
/// made when the dialog appears, closed when the dialog goes away.
///
/// A click on the dimmed window never closes it, so a typed description is not lost by accident; while a report is on
/// its way Esc and the close button are gone too.
struct ProblemReportDialog: View {
    @StateObject private var model: ProblemReportModel
    let isSignedIn: Bool
    let onClose: () -> Void
    @State private var showsLog = false
    /// The log split into lines when it is first shown, and kept: a body never splits megabytes of text again.
    @State private var logLines: [Substring] = []
    @State private var copied = false
    @State private var linkFailed = false
    @FocusState private var editing: Bool

    init(makeModel: @escaping @MainActor () -> ProblemReportModel, isSignedIn: Bool, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: makeModel())
        self.isSignedIn = isSignedIn
        self.onClose = onClose
    }

    private static let logCorner = SVScrollCorner.container(radius: Theme.Radius.control)
    /// The inset `NSTextView` puts before each line (`lineFragmentPadding`); the placeholder starts where typing does.
    private static let textViewLineInset: CGFloat = 5

    private var isSending: Bool { model.sendState == .sending }

    private var reportID: String? {
        if case .sent(let reportID) = model.sendState { reportID } else { nil }
    }

    var body: some View {
        SVDialog(title: reportID == nil ? AppCopy.problemReportTitle : AppCopy.problemReportSentTitle,
                 dismissOnScrim: false, onClose: isSending ? nil : onClose) {
            if let reportID {
                receipt(reportID)
            } else {
                form
            }
        } footer: {
            if reportID == nil {
                SVOverlayButton(title: CreatorCopy.cancel, disabled: isSending, action: onClose)
                SVOverlayButton(title: sendTitle, kind: .primary, isBusy: isSending, disabled: !model.canSend) {
                    editing = false
                    model.send()
                }
            } else {
                SVOverlayButton(title: L10n.AppDictionary.dictionaryImportDoneAction, kind: .primary, action: onClose)
            }
        }
        .onAppear { model.open() }
        .onDisappear { model.close() }
    }

    private var sendTitle: String {
        model.sendState == .failed(.retryable) ? AppCopy.tryAgain : AppCopy.problemReportSend
    }

    // MARK: - Before sending

    private var form: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            descriptionField
            if model.isDescriptionTooLong {
                note(AppCopy.problemReportTooLong(model.userDescription.unicodeScalars.count,
                                                  ProblemReport.descriptionLimit), color: Theme.Colors.error)
            }
            logSection
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                note(isSignedIn ? AppCopy.problemReportPrivacyNoteSignedIn : AppCopy.problemReportPrivacyNote,
                     color: Theme.Colors.textMuted)
                SVLink(title: AppCopy.privacyPolicy) { open(SupportLinks.privacy) }
            }
            if case .failed(let error) = model.sendState {
                failure(error)
            }
            if linkFailed {
                note(CreatorCopy.contactOpenFailed, color: Theme.Colors.error)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Read-only while a report is on its way: `disabled` stops the pointer, not the keyboard of an editor that already
    /// has focus, and words typed after Send are not in the report.
    private var descriptionText: Binding<String> {
        isSending ? .constant(model.userDescription) : $model.userDescription
    }

    private var descriptionField: some View {
        TextEditor(text: descriptionText)
            .font(Typography.body())
            .foregroundStyle(isSending ? Theme.Colors.textMuted : Theme.Colors.textPrimary)
            .scrollContentBackground(.hidden)
            // The caret drives a text editor's scrolling: it gets no design-system thumb, only no system scroller.
            .scrollIndicators(.never)
            .focused($editing)
            .disabled(isSending)
            .accessibilityLabel(AppCopy.problemReportPlaceholder)
            .padding(Theme.Spacing.sm)
            .frame(height: nightScaled(110))
            .overlay(alignment: .topLeading) {
                if model.userDescription.isEmpty {
                    Text(AppCopy.problemReportPlaceholder)
                        .font(Typography.body()).foregroundStyle(Theme.Colors.textMuted)
                        .padding(.horizontal, Theme.Spacing.sm + Self.textViewLineInset)
                        .padding(.top, Theme.Spacing.sm)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(Theme.Colors.cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .stroke(editing ? Theme.Colors.accentFill : Theme.Colors.nightBorder, lineWidth: editing ? 2 : 1))
    }

    @ViewBuilder
    private var logSection: some View {
        switch model.logState {
        case .reading:
            HStack(spacing: Theme.Spacing.sm) {
                SVBusyIndicator()
                Text(AppCopy.problemReportReading)
                    .font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
            }
            .frame(minHeight: nightScaled(28))
        case .ready(let log):
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.md) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        note(Self.summary(of: log), color: Theme.Colors.textSecondary, font: Typography.control())
                        if log.scope == .currentRun {
                            note(AppCopy.problemReportEarlierUnread, color: Theme.Colors.textMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    SVIconButton(systemImage: showsLog ? "eye.slash" : "eye",
                                 label: showsLog ? AppCopy.problemReportHideLog : AppCopy.problemReportViewLog) {
                        if logLines.isEmpty {
                            logLines = log.text.split(separator: "\n", omittingEmptySubsequences: false)
                        }
                        showsLog.toggle()
                    }
                    .accessibilityValue(showsLog ? CreatorCopy.expanded : CreatorCopy.collapsed)
                }
                if showsLog { logBox }
            }
        }
    }

    /// The size is that of the text the eye button shows, not of the compressed file.
    private static func summary(of log: ProblemReportLog) -> String {
        let size = Int64(log.text.utf8.count)
            .formatted(ByteCountFormatStyle(style: .memory, locale: AppLocale.resolutionLocale))
        return switch log.scope {
        case .last24Hours: AppCopy.problemReportLogsDay(size)
        case .currentRun: AppCopy.problemReportLogsRun(size)
        case .unavailable: AppCopy.problemReportLogsUnavailable
        }
    }

    /// Lines are laid out as they scroll into view. The box gives up height before the dialog outgrows a short window.
    private var logBox: some View {
        SVScrollView(corner: Self.logCorner) {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                ForEach(logLines.indices, id: \.self) { index in
                    Text(logLines[index].isEmpty ? " " : String(logLines[index]))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(Typography.mono())
            .foregroundStyle(Theme.Colors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.leading, .vertical], Theme.Spacing.md)
            .padding(.trailing, max(Theme.Spacing.md, Self.logCorner.thumbClearance))
        }
        .background(Theme.Colors.mainBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        .frame(minHeight: nightScaled(96), maxHeight: nightScaled(200))
    }

    private func failure(_ error: ProblemReportUploadError) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            note(Self.message(for: error), color: Theme.Colors.error, font: Typography.control())
            if error == .rejected {
                SVLink(title: SupportLinks.email + " ↗") { open(SupportLinks.gmailCompose) }
                    .help(CreatorCopy.openInGmail)
                    .accessibilityLabel(SupportLinks.email + ", " + CreatorCopy.openInGmail)
            }
        }
    }

    private static func message(for error: ProblemReportUploadError) -> String {
        switch error {
        case .retryable: AppCopy.problemReportFailed
        case .rateLimited(let seconds?): AppCopy.problemReportRateLimitedMinutes(waitMinutes(seconds: seconds))
        case .rateLimited(nil): AppCopy.problemReportRateLimited
        case .rejected: AppCopy.problemReportRejected
        }
    }

    /// Rounded up, and never zero: the wait the user is told does not end before the backend's.
    static func waitMinutes(seconds: Int) -> Int {
        max(1, seconds / 60 + (seconds % 60 == 0 ? 0 : 1))
    }

    private func note(_ text: String, color: Color, font: Font = Typography.caption()) -> some View {
        Text(text).font(font).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func open(_ url: URL) {
        linkFailed = !NSWorkspace.shared.open(url)
    }

    // MARK: - Sent

    private func receipt(_ reportID: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text(reportID)
                    .font(Typography.chapterTitle())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                copyButton(reportID)
            }
            note(AppCopy.problemReportQuoteID, color: Theme.Colors.textSecondary, font: Typography.body())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    /// Shows a check mark for a moment after copying.
    @ViewBuilder
    private func copyButton(_ reportID: String) -> some View {
        if copied {
            SVIconButton(systemImage: "checkmark", label: L10n.Notices.copied) {}
        } else {
            SVIconButton(asset: "OnboardingCopy", label: L10n.Common.actionCopy) {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(reportID, forType: .string)
            }
        }
    }
}
