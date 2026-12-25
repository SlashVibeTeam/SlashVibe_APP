import Foundation
import SlashVibeDomain
import Testing

@Suite
struct LogErrorLabelTests {
    private struct Payload: Decodable {
        struct Item: Decodable {
            let amount: Int
        }
        let items: [Item]
    }

    @Test
    func decodingErrorIsLabelledByKindAndFieldWithoutTheDecodedText() throws {
        let body = Data(#"{"items":[{"amount":"PRIVATE-MARKER"}]}"#.utf8)

        let error = #expect(throws: DecodingError.self) { try JSONDecoder().decode(Payload.self, from: body) }

        #expect(LogErrorLabel.describe(try #require(error)) == "typeMismatch at items.0.amount")
    }

    @Test
    func otherErrorIsLabelledByDomainAndCode() {
        let error = NSError(domain: "probe", code: 7, userInfo: [NSLocalizedDescriptionKey: "PRIVATE-MARKER"])

        #expect(LogErrorLabel.describe(error) == "probe 7")
    }
}
