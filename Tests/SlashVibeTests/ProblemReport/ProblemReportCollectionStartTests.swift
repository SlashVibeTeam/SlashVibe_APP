import Foundation
import Testing
@testable import SlashVibeApp

@MainActor
@Suite("Problem report collection start")
struct ProblemReportCollectionStartTests {
    private let first = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func laterLaunchesKeepTheTimeOfTheFirstOne() {
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        #expect(ProblemReportComposition.logCollectionStart(in: defaults, now: first) == first)
        let later = first.addingTimeInterval(86_400)
        #expect(ProblemReportComposition.logCollectionStart(in: defaults, now: later) == first)
    }

    /// An unreadable value and one ahead of the clock both start over, so nothing older than now is read.
    @Test
    func anUnusableValueStartsOverFromNow() {
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        for stored in ["yesterday", first.addingTimeInterval(86_400)] as [Any] {
            defaults.set(stored, forKey: AppPreferenceKeys.ProblemReport.logCollectionStart)
            #expect(ProblemReportComposition.logCollectionStart(in: defaults, now: first) == first)
        }
    }
}
