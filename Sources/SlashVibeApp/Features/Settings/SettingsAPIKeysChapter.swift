#if DEBUG
import SwiftUI

/// API keys: key per feature, your own keys, apps signed in through SlashVibe account OAuth. Not built yet: every
/// control is disabled and the page says so (`SVMockNotice`); the real speech source is in Settings › Voice.
/// Debug builds only: Release builds have no API Keys chapter.
struct SettingsAPIKeysChapter: View {
    private var sources: [SVSelect.Option] {
        [.init(id: "credits", title: AppCopy.slashVibeCredits),
         .init(id: "work", title: "OpenAI · \(AppCopy.keyWork)", icon: "V2ProviderOpenAI"),
         .init(id: "personal", title: "Anthropic · \(AppCopy.keyPersonal)", icon: "V2ProviderAnthropic")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SVSettingsGroupLabel(title: AppCopy.features) { Text(AppCopy.ownKeyNoCredits) }
            SVSettingsCard {
                SVSettingsRow(title: AppCopy.dictation, hint: AppCopy.speechToText) {
                    SVSelect(options: Array(sources.prefix(2)), selection: .constant("credits")).disabled(true).opacity(0.45)
                }
                // Only dictation and AI writing are listed; To-do and Meeting are not built.
                SVSettingsRow(title: AppCopy.aiWriting, hint: AppCopy.polishAndRewrite, showsDivider: false) {
                    SVSelect(options: sources, selection: .constant("personal")).disabled(true).opacity(0.45)
                }
            }
            SVSettingsGroupLabel(title: AppCopy.yourProviderKeys) {
                SVSmallButton(title: AppCopy.signInModelAccount, disabled: true) {}
                SVSmallButton(title: AppCopy.addKey, disabled: true) {}
            }
            SVSettingsCard {
                keyRow("V2ProviderOpenAI", AppCopy.keyWork, AppCopy.notUsed, "sk-…3f9a", rejected: false)
                keyRow("V2ProviderAnthropic", AppCopy.keyPersonal, AppCopy.usedBy(AppCopy.aiWriting), "sk-ant-…91c2", rejected: false)
                keyRow("V2ProviderElevenLabs", AppCopy.keyOldLaptop, AppCopy.notUsed, "xi-…7d10", rejected: true, last: true)
            }
            SVSettingsGroupLabel(title: AppCopy.appsSignedIn) { Text(AppCopy.liteAndPro) }
            SVSettingsCard {
                appRow("Home build", AppCopy.usedAgo(AppFormat.relative(Date().addingTimeInterval(-120)), 412),
                       [AppCopy.dictation, AppCopy.aiWriting].joined(separator: ", "))
                appRow("Raycast extension", AppCopy.usedAgo(AppFormat.relative(Date().addingTimeInterval(-86_400)), 96),
                       AppCopy.dictation, last: true)
            }
            SVMockNotice(text: AppCopy.mockKeysNotice)
        }
    }

    /// Design spec `.st-chip` (32×22, 1px stroke, radius 5, holds the provider mark) + monospaced mask column 112
    /// + status column 128.
    private func keyRow(_ provider: String, _ name: String, _ hint: String, _ masked: String, rejected: Bool, last: Bool = false) -> some View {
        SVSettingsRow(title: name, hint: hint, showsDivider: !last) {
            SVIcon(asset: provider, size: nightScaled(16)).foregroundStyle(Theme.Colors.textPrimary)
                .frame(width: nightScaled(32), height: nightScaled(22))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.Colors.nightBorder, lineWidth: 1))
        } trailing: {
            Text(masked).font(Typography.mono()).foregroundStyle(Theme.Colors.textMuted)
                .frame(width: nightScaled(112), alignment: .leading)
            // An empty column still takes its width so the mask columns align; frame has no effect on an empty Group.
            ZStack(alignment: .leading) {
                if rejected {
                    Text(AppCopy.keyRejected).font(Typography.control()).foregroundStyle(Theme.Colors.error)
                }
            }
            .frame(width: nightScaled(128), alignment: .leading)
            SVSmallButton(title: rejected ? AppCopy.replace : AppCopy.remove, disabled: true) {}
        }
    }

    private func appRow(_ name: String, _ hint: String, _ scope: String, last: Bool = false) -> some View {
        SVSettingsRow(title: name, hint: hint, showsDivider: !last) {
            Text(scope).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
            SVSmallButton(title: AppCopy.disconnect, kind: .danger, disabled: true) {}
        }
    }
}
#endif
