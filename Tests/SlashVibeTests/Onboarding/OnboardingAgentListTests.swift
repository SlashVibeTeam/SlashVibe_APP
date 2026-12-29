import AppKit
import Foundation
import SlashVibeInfrastructure
import SwiftUI
import Testing
@testable import SlashVibeApp

/// A store with nothing switched on by the user, on temporary paths and ephemeral preferences. Its installer knows no
/// provider, so nothing is read from or written to an agent's configuration.
@MainActor
func makeUntouchedAgentStore() -> HookIntegrationStore {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("onboarding-agent-list-\(UUID().uuidString)", isDirectory: true)
    let installer = HookInstaller(
        relayBundledURL: dir.appendingPathComponent("bundled-relay"),
        relayDestinationURL: dir.appendingPathComponent("hook-relay"),
        manifestURL: dir.appendingPathComponent("hook-manifest.json"),
        providers: [],
        slashvibeVersion: "test"
    )
    return HookIntegrationStore(defaults: makeEphemeralDefaults().defaults, installer: installer)
}

@MainActor
@Suite
struct OnboardingAgentListTests {
    /// The room the onboarding canvas leaves between its header and its footer.
    nonisolated static let canvas = CGSize(width: 1166, height: 610)

    @Test func agentListStaysDarkWhenTheAppAppearanceIsLight() throws {
        let store = makeUntouchedAgentStore()
        let light = try render(store, appearance: .aqua, scheme: .light)
        let dark = try render(store, appearance: .darkAqua, scheme: .dark)
        // Two blank rasters would match too: the white text must be there.
        try #require(contains(light) { $0.greenComponent > 0.6 })
        #expect(light.representation(using: .png, properties: [:]) == dark.representation(using: .png, properties: [:]))
    }

    @Test func aFailedConnectionIsToldUnderTheLineup() async throws {
        // The installer knows no provider, so connecting fails.
        let store = makeUntouchedAgentStore()
        let quiet = try render(store, appearance: .darkAqua, scheme: .dark)
        store.setEnabled(true, for: .claudeCode)
        try #require(await eventuallyHolds("the failed connection reports back") { @MainActor in !store.isInFlight(.claudeCode) })
        let failed = try render(store, appearance: .darkAqua, scheme: .dark)
        // The bottom quarter holds only the message area, so red there is the reason and not the line under the icon.
        let red: (NSColor) -> Bool = { $0.redComponent > 0.6 && $0.greenComponent < 0.35 }
        #expect(!contains(quiet, fromHeight: 0.75, where: red))
        #expect(contains(failed, fromHeight: 0.75, where: red))
    }

    @Test(.bug(id: "onboarding-agent-switch-flicker",
               "The line under an agent's icon vanished for a spinner as soon as its switch was clicked"))
    func aConnectionThatHasOnlyJustStartedStillShowsTheLineUnderTheIcon() throws {
        let store = makeUntouchedAgentStore()
        let before = try render(store, appearance: .darkAqua, scheme: .dark)
        store.setEnabled(true, for: .claudeCode)
        try #require(store.isInFlight(.claudeCode))
        let started = try render(store, appearance: .darkAqua, scheme: .dark)
        #expect(started.tiffRepresentation == before.tiffRepresentation, "the page looks as it did before the click")
    }

    private func render(_ store: HookIntegrationStore, appearance: NSAppearance.Name,
                        scheme: ColorScheme) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: OnboardingAgentList(store: store)
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .background(Color.black)
            .environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: Self.canvas)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    private func contains(_ image: NSBitmapImageRep, fromHeight fraction: Double = 0,
                          where matches: (NSColor) -> Bool) -> Bool {
        stride(from: 0, to: image.pixelsWide, by: 2).contains { x in
            stride(from: Int(Double(image.pixelsHigh) * fraction), to: image.pixelsHigh, by: 2).contains { y in
                image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB).map(matches) ?? false
            }
        }
    }
}
