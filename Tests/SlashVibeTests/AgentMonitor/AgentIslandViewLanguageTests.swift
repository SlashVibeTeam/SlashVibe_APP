import Foundation
import SwiftUI
import Testing
@testable import SlashVibeApp

@Suite(.serialized)
@MainActor
struct AgentIslandViewLanguageTests {
    /// The island stays on screen and redraws only when the agent snapshot changes; its empty-state copy follows a language switch through the locale dependency.
    @Test(.bug(id: "agent-island-empty-peek-stale-language", "The expanded empty Agent Island still shows the Chinese \"no sessions\" text after switching to English"))
    func emptyPeekFollowsLanguageSwitch() async throws {
        let env = IslandProjectionEnv()
        defer { env.cleanup() }
        let model = env.makeModel()
        model.togglePeek()
        let size = CGSize(width: 420, height: 360)
        let motion = AgentIslandMotionController(initialPresentation: model.presentationState, initialSize: size)
        let rasters = try await rasterAcrossLanguageSwitch(size: size) {
            AnyView(AgentIslandView(model: model, motion: motion, onDragEnded: { _ in }, onDragStateChange: { _ in })
                .frame(width: size.width, height: size.height)
                .background(.black))
        }
        #expect(rasters.chinese != rasters.english)
        #expect(rasters.switched == rasters.english)
    }
}
