import Foundation
import Testing
@testable import SlashVibeInfrastructure

@Suite("Public auth failure labels")
struct AuthFailureLabelTests {
    @Test(.bug(id: "auth-unknown-public-message",
               "A server response using the fallback code exposed its message in the public log"))
    func anUnknownFailureShowsOnlyItsCodeWhetherDecodedOrSynthesized() throws {
        let response = Data(#"{"code":"AUTH_UNKNOWN","message":"private diagnostic"}"#.utf8)
        let fallback = "Auth request failed with status 503."
        let decoded = SlashVibeAuthClient.serverError(from: response, fallbackMessage: fallback)
        let synthesized = SlashVibeAuthClient.serverError(from: Data(), fallbackMessage: fallback)
        try #require(decoded == .server(code: "AUTH_UNKNOWN", message: "private diagnostic"))
        try #require(synthesized == .server(code: "AUTH_UNKNOWN", message: fallback))

        #expect(SlashVibeAuthSession.failureLabel(for: decoded) == "AUTH_UNKNOWN")
        #expect(SlashVibeAuthSession.failureLabel(for: synthesized) == "AUTH_UNKNOWN")
    }

    @Test(.bug(id: "auth-public-error-code", "The unrecognized code field could contain arbitrary server text"),
          arguments: [
              ("AUTH_REFRESH_INVALID", "AUTH_REFRESH_INVALID"),
              ("reader@example.invalid", "AUTH_UNKNOWN"),
              ("PRIVATE_DIAGNOSTIC", "AUTH_UNKNOWN"),
          ])
    func onlyKnownSignOutReasonsReachThePublicLog(code: String, label: String) throws {
        let response = Data(#"{"code":"\#(code)","message":"diagnostic"}"#.utf8)
        let error = SlashVibeAuthClient.serverError(from: response, fallbackMessage: "fallback")
        try #require(error == .server(code: code, message: "diagnostic"))

        #expect(SlashVibeAuthSession.failureLabel(for: error) == label)
    }
}
