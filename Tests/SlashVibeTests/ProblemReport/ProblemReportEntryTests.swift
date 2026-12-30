import AppKit
import SlashVibeApplication
import SlashVibeDeviceClient
import SwiftUI
import Testing
@testable import SlashVibeApp

/// The ways into the problem report dialog. Every entry takes its action from the same place and is not drawn without
/// one; the sidebar status row and the status panel's copy of it stay pixel for pixel on top of each other.
@MainActor
@Suite("Problem report entry points")
struct ProblemReportEntryTests {
    private static let canvas = CGSize(width: 420, height: 520)

    @Test
    func aBuildWithoutProblemReportsOffersNoWayToOpenTheDialog() {
        let offersAnEntry = ShellRouter().reportBugAction(nil) != nil

        #expect(!offersAnEntry)
    }

    @Test(.bug(id: "problem-report-during-onboarding", "Standalone Settings offered a report it could not present"))
    func onlySettingsWithADialogHostOffersAReport() throws {
        let standalone = SettingsContinuousView(initialChapter: .about, onBack: {})
        #expect(standalone.onReportBug == nil)

        let router = ShellRouter()
        let action = router.reportBugAction { preconditionFailure("Only the dialog creates a report") }
        let settings = SettingsContinuousView(initialChapter: .about, onReportBug: action, onBack: {})
        let report = try #require(settings.onReportBug)
        report()
        #expect(router.overlay == .problemReport)
    }

    @Test
    func theBugButtonAppearsLeftOfUpdatesAndMovesNothing() throws {
        let without = try ink(in: render(sidebar(onReportBug: nil)))
        let with = try ink(in: render(sidebar(onReportBug: {})))

        // The ring and the update button are where they were; the only new ink sits between them, next to updates.
        #expect(without.isSubset(of: with))
        let added = with.subtracting(without)
        let addedColumns = added.map(\.x)
        let updateColumns = without.map(\.x).filter { $0 > Int(Self.canvas.width) / 4 }
        let updateLeading = try #require(updateColumns.min())
        #expect(!added.isEmpty)
        #expect(try #require(addedColumns.max()) < updateLeading)
        #expect(updateLeading - (try #require(addedColumns.max())) < Int(nightScaled(28)))
    }

    @Test
    func theStatusPanelRowStaysOnTheSidebarRowWithTheBugButton() throws {
        // The row is drawn on the panel's surface: over another one, the edge pixels of the icons differ.
        let row = try ink(in: render(sidebar(onReportBug: {}).background(Theme.Colors.popover)))
        let panel = try ink(in: render(statusPanel(onReportBug: {})))
        let top = try #require(row.map(\.y).min()) - 2

        // Both rows are bottom-anchored in the same canvas, so the same button lands on the same pixels.
        #expect(!row.isEmpty)
        #expect(panel.filter { $0.y >= top } == row)
    }

    private var account: AccountDisplay { AccountDisplay(AccountCoordinator.Snapshot()) }

    private func screen() -> ScreenPresentationModel {
        ScreenPresentationModel(coordinator: ScreenCoordinator(
            voiceCoordinator: IdleVoiceState(),
            transport: UnconnectedRuntimePort(),
            projectionPublisher: DeviceRuntimeIPCProjectionPublisher(transport: UnconnectedProjectionLink()),
            endpointStore: DeviceEndpointStore()))
    }

    /// The row where `Sidebar` puts it: xxl from the leading and bottom edges.
    private func sidebar(onReportBug: (() -> Void)?) -> some View {
        SidebarStatusRow(account: account, updateBadge: nil, device: screen(), onOpen: {}, onReportBug: onReportBug)
            .frame(width: StatusPanelPopover.rowWidth)
            .padding(.leading, Theme.Spacing.xxl)
            .padding(.bottom, Theme.Spacing.xxl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }

    /// The panel where `ShellOverlayLayer` puts it.
    private func statusPanel(onReportBug: (() -> Void)?) -> some View {
        StatusPanelPopover(account: account, updateBadge: nil, appVersion: "", device: screen(),
                           onUpdate: { _ in }, onOpenPlans: {}, onClose: {}, onReportBug: onReportBug)
            .padding(.leading, Theme.Spacing.xxl - StatusPanelPopover.rowLeadingInset)
            .padding(.bottom, Theme.Spacing.xxl - StatusPanelPopover.rowBottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }

    private func render(_ view: some View) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .background(Color.black)
            .environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: Self.canvas)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    private struct Pixel: Hashable {
        let x: Int
        let y: Int
    }

    /// The icon pixels of the bottom status row, in points: what is clearly brighter than the canvas and the panel.
    private func ink(in image: NSBitmapImageRep) -> Set<Pixel> {
        let scale = CGFloat(image.pixelsWide) / Self.canvas.width
        let rowTop = Self.canvas.height - Theme.Spacing.xxl - nightScaled(28)
        var pixels: Set<Pixel> = []
        for y in Int(rowTop * scale)..<image.pixelsHigh {
            for x in 0..<image.pixelsWide {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.redComponent > 0.55 else { continue }
                pixels.insert(Pixel(x: Int(CGFloat(x) / scale), y: Int(CGFloat(y) / scale)))
            }
        }
        return pixels
    }
}
