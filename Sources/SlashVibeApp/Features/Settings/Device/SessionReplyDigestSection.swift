import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Settings › Device: Reply digest (unofficial). Digests are provided by a Reply digest plugin, whose model service settings live in the plugin;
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
                        // The reason comes from the plugin and varies in length: it wraps on its own line so it does not squeeze the state on the right.
                        Text(failureText)
                            .font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, SettingsChrome.rowVerticalPadding)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var stateText: String {
        digest.isAvailable ? AppCopy.replyDigestOn(digest.snapshot.digestedCount) : AppCopy.replyDigestOff
    }

    private var hint: String {
        digest.isAvailable ? AppCopy.replyDigestProvidedHint : AppCopy.replyDigestNeedsPluginHint
    }

    private var failureText: String? {
        guard digest.isAvailable, let failure = digest.snapshot.lastFailure else { return nil }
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
