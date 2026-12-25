import Foundation
import SwiftUI
import Testing
@testable import SlashVibeApp

@Suite(.serialized)
@MainActor
struct OnboardingLanguageSwitchTests {
    @Test(.bug(id: "onboarding-key-badges-stale-language", "After switching onboarding to English, the key labels on the device picture of the key introduction page are still in Chinese"))
    func buttonBadgesFollowLanguageSwitch() async throws {
        let device = OnboardingControllerLayout.displaySize
        let labelRoom: CGFloat = 120
        let rasters = try await rasterAcrossLanguageSwitch(
            size: CGSize(width: device.width, height: device.height + labelRoom)
        ) {
            AnyView(OnboardingButtonBadges(crop: OnboardingMotionGeometry.controllerBounds)
                .frame(width: device.width, height: device.height)
                .padding(.top, labelRoom)
                .background(.black))
        }
        #expect(rasters.chinese != rasters.english)
    }

    @Test func agentListFollowsLanguageSwitch() async throws {
        let store = makeUntouchedAgentStore()
        let size = OnboardingAgentListTests.canvas
        let rasters = try await rasterAcrossLanguageSwitch(size: size) {
            AnyView(OnboardingAgentList(store: store)
                .frame(width: size.width, height: size.height)
                .background(.black))
        }
        #expect(rasters.chinese != rasters.english)
    }
}
