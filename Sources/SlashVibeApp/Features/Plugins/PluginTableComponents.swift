import Foundation
import SwiftUI
import SlashVibeDomain

enum PluginStatusTone { case running, pending, error, stopped }

/// Columns of the process table: the plugin name takes the remaining width and the other four columns have fixed width (design mock V2Plugins `.pm-*`).
/// When the table cannot fit all columns, secondary columns are collapsed per `collapseOrder`, and the plugin name column keeps at least `nameMinWidth`.
enum PluginTableColumns {
    static let unmeasured = "—"
    static let widths: [CGFloat?] = [nil, nightScaled(64), nightScaled(84), nightScaled(104), nightScaled(52)]
    /// Minimum width of the plugin name column: enough for the icon, name, and short status phrase.
    static let nameMinWidth = nightScaled(180)
    /// Collapse plans tried in order (column indexes): first collapse CPU and memory (still present in the detail metric blocks), then uptime. Plugin name and switch are always kept.
    static let collapseOrder: [Set<Int>] = [[], [1, 2], [1, 2, 3]]
    /// The plan when collapsed to the minimum: only plugin name and switch remain.
    static var mostCollapsed: Set<Int> { collapseOrder[collapseOrder.count - 1] }
    /// Sum of the left and right padding of a row and the table card (`processTable`'s xs, the row's md).
    static let horizontalChrome = 2 * (Theme.Spacing.xs + Theme.Spacing.md)

    /// Columns to collapse at table width `tableWidth`: take the first plan that fits, and collapse to the minimum when none fit.
    static func hiddenColumns(tableWidth: CGFloat) -> Set<Int> {
        collapseOrder.first { minimumTableWidth(hiding: $0) <= tableWidth } ?? mostCollapsed
    }

    /// Minimum width of the whole table after collapsing `hidden`.
    static func minimumTableWidth(hiding hidden: Set<Int>) -> CGFloat {
        let fixed = widths.indices.filter { !hidden.contains($0) }.compactMap { widths[$0] }
        return nameMinWidth + fixed.reduce(0, +) + Theme.Spacing.sm * CGFloat(fixed.count) + horizontalChrome
    }

    static var header: [PluginTableRow<EmptyView>.Cell] {
        [.muted(AppCopy.pluginsColumnPlugin), .muted(AppCopy.pluginsColumnCPU), .muted(AppCopy.pluginsColumnMemory),
         .muted(AppCopy.pluginsColumnUptime), .muted(AppCopy.pluginsColumnOn)]
    }
}

struct PluginTableRow<Toggle: View>: View {
    enum Cell {
        case plugin(status: DevicePluginStatus?, name: String, state: (text: String, tone: PluginStatusTone), onDevice: Bool)
        case text(String)
        case muted(String)
        case toggle
        case empty
    }

    let cells: [Cell]
    let isHeader: Bool
    /// Columns (indexes) collapsed at narrow widths, from `PluginTableColumns.hiddenColumns`.
    let hiddenColumns: Set<Int>
    var toggle: Toggle

    init(cells: [Cell], isHeader: Bool, hiddenColumns: Set<Int>, @ViewBuilder toggle: () -> Toggle) {
        self.cells = cells
        self.isHeader = isHeader
        self.hiddenColumns = hiddenColumns
        self.toggle = toggle()
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ForEach(Array(cells.enumerated()).filter { !hiddenColumns.contains($0.offset) }, id: \.offset) { index, cell in
                let width = PluginTableColumns.widths[index]
                content(cell)
                    .frame(width: width, alignment: index == 0 ? .leading : .trailing)
                    .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
            }
        }
        .frame(minHeight: nightScaled(isHeader ? 36 : 58))
    }

    @ViewBuilder
    private func content(_ cell: Cell) -> some View {
        switch cell {
        case .plugin(let status, let name, let state, let onDevice):
            HStack(spacing: Theme.Spacing.md) {
                PluginIconTile(status: status, side: nightScaled(32))
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    PluginNameLine(name: name, font: Typography.body(.medium), status: status, showsBadge: true)
                    HStack(spacing: Theme.Spacing.sm) {
                        PluginStatusDot(tone: state.tone)
                        Text(state.text).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
                            .help(state.text)
                        if onDevice {
                            HStack(spacing: Theme.Spacing.xs) {
                                SVIcon(asset: "V2Monitor", size: nightScaled(11))
                                Text(AppCopy.pluginsOnDevice).font(Typography.caption(.medium))
                            }
                            .foregroundStyle(Theme.Colors.textPrimary)
                            .padding(.horizontal, Theme.Spacing.xs).padding(.vertical, nightScaled(1))
                            .background(Theme.Colors.logoAccent.opacity(0.16),
                                        in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        }
                    }
                }
            }
        case .text(let text):
            Text(text).font(isHeader ? Typography.caption() : Typography.control(.medium)).monospacedDigit()
                .foregroundStyle(isHeader ? Theme.Colors.textMuted : Theme.Colors.textPrimary).lineLimit(1)
        case .muted(let text):
            Text(text).font(isHeader ? Typography.caption() : Typography.control()).monospacedDigit()
                .foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
                .help(text == PluginTableColumns.unmeasured ? AppCopy.pluginsMetricNotMeasured : "")
        case .toggle:
            toggle
        case .empty:
            Color.clear.frame(height: 1)
        }
    }
}

extension PluginTableRow where Toggle == EmptyView {
    init(cells: [Cell], isHeader: Bool, hiddenColumns: Set<Int>) {
        self.init(cells: cells, isHeader: isHeader, hiddenColumns: hiddenColumns) { EmptyView() }
    }
}

/// The plugin name line: name, type tag, plugin badge. When it does not fit, the badge is collapsed first, then the type tag, and the name always stays;
/// when only the name still does not fit it wraps per `nameLineLimit`, and is truncated beyond that.
struct PluginNameLine: View {
    let name: String
    let font: Font
    let status: DevicePluginStatus?
    let showsBadge: Bool
    var nameLineLimit = 1

    var body: some View {
        let kind = status?.isSpeechRecognition == true ? AppCopy.pluginsKindSpeech : nil
        let badge = showsBadge ? status?.badge.flatMap { $0.isEmpty ? nil : $0 } : nil
        ViewThatFits(in: .horizontal) {
            line(kind: kind, badge: badge)
            line(kind: kind, badge: nil)
            Text(name).font(font).foregroundStyle(Theme.Colors.textPrimary).lineLimit(nameLineLimit)
                .fixedSize(horizontal: false, vertical: true)
        }
        // One hover hint for the whole row: when the name is truncated or a tag is collapsed the full name is visible, and when there is a badge its explanation is appended.
        .help(badge.map { "\(name) · \(AppCopy.pluginsBadge($0))" } ?? name)
    }

    private func line(kind: String?, badge: String?) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text(name).font(font).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
            if let kind {
                PluginKindTag(title: kind)
            }
            // The sidebar badge set by the plugin itself, displayed as is.
            if let badge {
                Text(badge).font(Typography.caption(.semibold)).monospacedDigit()
                    .foregroundStyle(Theme.Colors.accentGreen).lineLimit(1)
            }
        }
    }
}

/// Plugin type tag (e.g. "Speech recognition"): a small outlined capsule beside the name.
struct PluginKindTag: View {
    let title: String

    var body: some View {
        Text(title).font(Typography.caption(.medium)).foregroundStyle(Theme.Colors.textMuted).lineLimit(1)
            .padding(.horizontal, Theme.Spacing.xs).padding(.vertical, nightScaled(1))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                .stroke(Theme.Colors.nightBorder, lineWidth: 1))
            .fixedSize()
    }
}

struct PluginStatusDot: View {
    let tone: PluginStatusTone
    var body: some View {
        Circle().fill(color).frame(width: nightScaled(6), height: nightScaled(6))
    }

    private var color: Color {
        switch tone {
        case .running: Theme.Colors.logoAccent
        case .pending: Theme.Colors.warning
        case .error: Theme.Colors.error
        case .stopped: Theme.Colors.textMuted
        }
    }
}

/// Plugin icon tile: the icon comes from `page.icon` in the package, and a generic icon is used if it cannot be read.
struct PluginIconTile: View {
    let status: DevicePluginStatus?
    let side: CGFloat

    var body: some View {
        Group {
            if let status {
                PluginIcon(status: status, size: side * 0.5)
            } else {
                SVIcon(asset: "V2Grid", size: side * 0.5)
            }
        }
        .foregroundStyle(Theme.Colors.inkSecondaryStrong)
        .frame(width: side, height: side)
        .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}
