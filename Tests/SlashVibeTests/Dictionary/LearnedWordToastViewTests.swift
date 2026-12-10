import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SwiftUI
import Testing
@testable import SlashVibeApp

@Suite(.serialized)
@MainActor
struct LearnedWordToastViewTests {
    @Test(.bug(id: "learned-word-toast-stale-language", "The learned-word toast still shows the Chinese \"added to dictionary / undo\" text after switching to English"))
    func toastFollowsLanguageSwitch() async throws {
        let model = LearnedWordToastModel()
        let date = Date(timeIntervalSince1970: 0)
        model.learning = UserDictionaryLearning(added: [UserDictionaryEntry(id: 1, word: "SlashVibe", createdAt: date, updatedAt: date, source: .learned)])
        let rasters = try await rasterAcrossLanguageSwitch(size: CGSize(width: 360, height: 48)) {
            AnyView(LearnedWordToastView(model: model, onUndo: {})
                .frame(width: 360, height: 48)
                .background(.black))
        }
        #expect(rasters.chinese != rasters.english)
    }
}
