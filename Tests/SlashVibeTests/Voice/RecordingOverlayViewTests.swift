import Foundation
import SwiftUI
import Testing
import SlashVibeDomain
@testable import SlashVibeApp

@Suite("RecordingOverlayView", .serialized)
struct RecordingOverlayViewTests {
    @Test @MainActor
    func genericFailureCopyDoesNotClaimLocalNetworkIsUnavailable() {
        let savedLanguage = UserDefaults.standard.object(forKey: AppLocale.preferenceKey)
        defer { UserDefaults.standard.set(savedLanguage, forKey: AppLocale.preferenceKey) }
        for (language, generic, offline) in [
            ("en", "Voice input failed\nPlease try again later", "Network unavailable\nCheck your connection"),
            ("zh-Hans", "\u{8BED}\u{97F3}\u{8F93}\u{5165}\u{5931}\u{8D25}\n\u{8BF7}\u{7A0D}\u{540E}\u{91CD}\u{8BD5}", "\u{7F51}\u{7EDC}\u{4E0D}\u{53EF}\u{7528}\n\u{8BF7}\u{68C0}\u{67E5}\u{7F51}\u{7EDC}\u{8FDE}\u{63A5}") // Chinese (Simplified) expected overlay messages: "Voice input failed / Please try again later", "Network unavailable / Check your network connection"
        ] {
            UserDefaults.standard.set(language, forKey: AppLocale.preferenceKey)
            #expect(L10n.resolve(UserFacingMessage(key: "voice.error.internal")) == generic)
            #expect(L10n.resolve(UserFacingMessage(key: "voice.error.networkUnavailable")) == offline)
        }
    }

    /// The failed-state capsule is not redrawn by the recording waveform, so on a language switch only the locale dependency refreshes its copy.
    @Test(.bug(id: "voice-capsule-failure-stale-language", "The failed-state recording capsule still shows the Chinese retry text after switching to English"))
    @MainActor
    func failureCapsuleFollowsLanguageSwitch() async throws {
        let rasters = try await rasterAcrossLanguageSwitch(size: CGSize(width: 320, height: 144)) {
            AnyView(VoiceCapsule(state: .failed, samples: [], message: nil)
                .padding(48)
                .frame(width: 320, height: 144)
                .background(.black))
        }
        #expect(rasters.chinese != rasters.english)
        #expect(rasters.switched == rasters.english)
    }
}
