import Foundation
import SwiftUI
import SlashVibeApplication

/// "Overview / Settings / Output" in the detail.
struct PluginDetailTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let titles: [(Value, String)]

    var body: some View {
        HStack(spacing: nightScaled(0)) {
            ForEach(titles, id: \.0) { value, title in
                Button { selection = value } label: {
                    Text(title).font(Typography.control(.medium))
                        .foregroundStyle(selection == value ? Theme.Colors.textPrimary : Theme.Colors.textMuted)
                        .padding(.horizontal, Theme.Spacing.md).frame(height: nightScaled(30))
                        .background(selection == value ? Theme.Colors.mainBackground : .clear,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.svPress)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .padding(nightScaled(3))
        .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}

/// Metric blocks in the detail overview, `perRow` blocks per row.
struct PluginStatTiles: View {
    let tiles: [PluginStatTile]
    let perRow: Int

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            ForEach(Array(stride(from: 0, to: tiles.count, by: perRow)), id: \.self) { start in
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(start..<min(start + perRow, tiles.count), id: \.self) { tiles[$0] }
                }
            }
        }
    }
}

struct PluginStatTile: View {
    let title: String
    let value: String
    var help: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(title).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
            Text(value).font(Typography.text(.sectionTitle, .medium)).monospacedDigit()
                .foregroundStyle(Theme.Colors.textPrimary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(Theme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.nightControl.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .help(help ?? "")
    }
}

/// Appearance of the "More" button in the page header and the top right of the detail.
struct PluginMoreFace: View {
    let page: Bool
    var body: some View {
        Image(systemName: "ellipsis").font(Typography.symbol(.control, .semibold))
            .foregroundStyle(Theme.Colors.textPrimary)
            .frame(width: nightScaled(page ? 36 : 32), height: nightScaled(page ? 36 : 32))
            .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Colors.nightBorder, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// The "Output" tab: the most recent output lines, with the full content in the log dialog.
struct PluginOutputTail: View {
    @ObservedObject var model: PluginLogModel
    let onOpenFull: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Group {
                if model.lines.isEmpty {
                    Text(CreatorCopy.pluginsLogEmpty).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        .frame(maxWidth: .infinity, minHeight: nightScaled(160))
                } else {
                    VStack(alignment: .leading, spacing: nightScaled(2)) {
                        ForEach(Array(model.lines.suffix(40).enumerated()), id: \.offset) { _, line in
                            Text(line.text).lineLimit(2).textSelection(.enabled)
                                .foregroundStyle(line.isError ? Theme.Colors.error : Theme.Colors.textSecondary)
                        }
                    }
                    .font(Typography.mono())
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Theme.Spacing.md)
            .background(Theme.Colors.mainBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            SVSmallButton(title: AppCopy.pluginsViewFullLog, action: onOpenFull)
        }
    }
}

/// Uptime: written per the UI language (e.g. "2 hr, 14 min"), at most two units.
enum PluginDuration {
    static func text(from start: Date, to end: Date) -> String {
        let seconds = max(0, end.timeIntervalSince(start))
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = AppLocale.resolutionLocale
        formatter.calendar = calendar
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = seconds < 60 ? [.second] : [.day, .hour, .minute]
        return formatter.string(from: seconds) ?? PluginTableColumns.unmeasured
    }
}

/// A read-only fact row below the page header: what the device screen shows (built-in / plugin / name picture) and who is using the microphone.
struct PluginDeviceFactsLine: View {
    @ObservedObject var device: DisplayCoordinator
    @ObservedObject var store: DevicePluginStore
    let micText: String

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text(AppCopy.pluginsDeviceScreenLine(screenText))
            Text("·")
            Text(AppCopy.pluginsMicLine(micText))
        }
        .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
    }

    private var screenText: String {
        guard device.connectionState.phase == .ready else { return AppCopy.pluginsDeviceNotConnected }
        switch store.shownSource {
        case .builtin?:
            return CreatorCopy.pluginsDisplaySourceMonitor
        case .plugin(let id)?:
            return pluginName(id)
        case .nameCard(let id)?:
            return "\(pluginName(id)) · \(CreatorCopy.pluginsDisplayNameCard)"
        case nil:
            return CreatorCopy.pluginsDisplaySourceUnknown
        }
    }

    private func pluginName(_ pluginID: String) -> String {
        store.status(pluginID)?.manifest.displayName ?? pluginID
    }
}
