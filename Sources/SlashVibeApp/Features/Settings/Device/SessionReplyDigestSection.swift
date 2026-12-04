import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Settings › Device: session summaries (unofficial). Summaries are provided by a session summaries plugin, whose model service settings live in the plugin;
/// this section only shows the state and the reason for the latest failure.
struct SessionReplyDigestSection: View {
    @ObservedObject var digest: AgentReplyDigestCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SVSettingsGroupLabel(AppCopy.replyDigestGroup)
            SVSettingsCard {
            Group {
            SVSettingsRow(title: AppCopy.replyDigestStatus, hint: hint, hintBelow: true,
                          showsDivider: failureText != nil) {
                Text(stateText)
                    .foregroundStyle(Theme.Colors.textMuted)
                    .lineLimit(1)
            }
            if let failureText {
                // The reason comes from the plugin and varies in length: it goes in the wrappable title slot so it does not squeeze the right side.
                SVSettingsRow(title: failureText, hintBelow: true, showsDivider: false,
                              titleColor: Theme.Colors.error) {
                    EmptyView()
                }
            }
            }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var stateText: String {
        digest.snapshot.isAvailable ? AppCopy.replyDigestOn(digest.snapshot.digestedCount) : AppCopy.replyDigestOff
    }

    private var hint: String {
        digest.snapshot.isAvailable ? AppCopy.replyDigestProvidedHint : AppCopy.replyDigestNeedsPluginHint
    }

    private var failureText: String? {
        guard digest.snapshot.isAvailable, let failure = digest.snapshot.lastFailure else { return nil }
        switch failure {
        case .needsSettings(_, let message), .transient(_, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AppCopy.replyDigestFailedUnknown : trimmed
        case .noResponse: return AppCopy.replyDigestNoResponse
        case .emptyResult: return AppCopy.replyDigestInvalid
        case .unavailable: return nil
        }
    }
}
