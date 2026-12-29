import Foundation
import Testing
import WebKit
@testable import SlashVibeApp

@MainActor
private final class FormEventRecorder {
    var events: [AccountStripeFormView.Event] = []
}

/// Source: docs/modules/Account/account-api.md, section "Stripe form".
@MainActor
@Suite
struct AccountStripeFormMessageTests {
    @Test("A page embedded in the payment form cannot report the payment complete; the form page still can report")
    func embeddedPageCannotReportFormEvents() async throws {
        let recorder = FormEventRecorder()
        let coordinator = AccountStripeFormView.Coordinator { recorder.events.append($0) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(coordinator, name: "account")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "account") }
        // The embedded page tells the form page once its own message is out, so "ready" always arrives second.
        webView.loadHTMLString("""
        <script>
        addEventListener("message", () => webkit.messageHandlers.account.postMessage({type: "ready"}));
        </script>
        <iframe srcdoc="<script>
        webkit.messageHandlers.account.postMessage({type: 'complete'});
        parent.postMessage('sent', '*');
        </script>"></iframe>
        """, baseURL: AccountStripeFormView.baseURL)

        try #require(await eventuallyHolds("the form page's own message arrives") { @MainActor in
            recorder.events.contains(.ready)
        })
        #expect(recorder.events == [.ready])
    }
}
