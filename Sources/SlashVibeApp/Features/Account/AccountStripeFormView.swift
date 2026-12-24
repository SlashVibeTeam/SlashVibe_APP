import AppKit
import SlashVibeDomain
import SlashVibeInfrastructure
import SwiftUI
import WebKit

/// Renders the bundled `AccountStripeForm.html` in a WKWebView, where Stripe.js runs checkout (Checkout Elements),
/// card replacement or bank verification. The card number is entered only in Stripe's iframe; `clientSecret`
/// reaches the page only through a JS call and is never logged.
struct AccountStripeFormView: NSViewRepresentable {
    enum Mode: String {
        case checkout, setup, action
    }

    /// Checkout session amounts in minor units; they follow the billing address. An item that cannot be read is nil.
    struct Totals: Equatable {
        var currency: String?
        var subtotal: Int?
        var tax: Int?
        var total: Int?
        var taxName: String?
        var taxPercentage: Double?
        /// Tax is settled: Stripe computed it from the address, or the session has no automatic tax.
        /// False only while waiting for the billing address.
        var taxReady: Bool
    }

    enum Event: Equatable {
        case ready
        case complete
        case totals(Totals)
        case error(String)
    }

    /// Text the page draws in its right column; text inside the Stripe form is localized by Stripe from `locale`.
    struct Copy {
        var title = ""
        var addressTitle = ""
        var submitLabel = ""
        var footnote = ""
    }

    /// Where the form sits inside the web page, in points. The full-window page lets the page fill the right column and
    /// places the form by this inset, so the form scrolls from anywhere in the column. When nil the form fills the
    /// page (the verification dialog).
    struct Inset: Equatable {
        var top: CGFloat
        var leading: CGFloat
        var width: CGFloat
    }

    let mode: Mode
    let form: AccountStripeForm
    var copy = Copy()
    var inset: Inset?
    let onEvent: (Event) -> Void

    /// The page loads with this https origin: postMessage between Stripe.js and its iframes needs a non-empty origin.
    /// Used only as the document origin; no request is ever sent to it.
    static let baseURL = URL(string: "https://app.slashvibe.ai/account-form/")!

    /// Hosts the page may navigate to: Stripe's own forms, verification pages (3DS) and static assets.
    static func allowsNavigation(to url: URL?) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" || url.absoluteString.hasPrefix(baseURL.absoluteString) { return true }
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["stripe.com", "stripe.network", "stripecdn.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onEvent: onEvent) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "account")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.start = startScript()
        guard let url = Bundle.main.url(forResource: "AccountStripeForm", withExtension: "html"),
              let html = try? String(contentsOf: url, encoding: .utf8) else {
            preconditionFailure("AccountStripeForm.html is missing from the app bundle")
        }
        webView.loadHTMLString(html, baseURL: Self.baseURL)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onEvent = onEvent
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "account")
    }

    private func startScript() -> String {
        var config: [String: Any] = [
            "mode": mode.rawValue,
            "publishableKey": form.publishableKey,
            "clientSecret": form.clientSecret,
            "locale": AppLocale.resolutionLocale.language.languageCode?.identifier ?? "auto",
            "title": copy.title,
            "addressTitle": copy.addressTitle,
            "submitLabel": copy.submitLabel,
            "footnote": copy.footnote,
            "edgeFade": Theme.Layout.scrollEdgeFade,
        ]
        if let inset {
            config["inset"] = ["top": inset.top, "leading": inset.leading, "width": inset.width]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else {
            preconditionFailure("Stripe form config must serialize")
        }
        return "svStart(\(json));"
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var onEvent: (Event) -> Void
        var start: String?

        init(onEvent: @escaping (Event) -> Void) {
            self.onEvent = onEvent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let start else { return }
            self.start = nil
            webView.evaluateJavaScript(start) { [weak self] _, error in
                if let error { self?.onEvent(.error(error.localizedDescription)) }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onEvent(.error(error.localizedDescription))
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            onEvent(.error(error.localizedDescription))
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            // Subframes load any https URL: 3DS verification pages are hosted by the card issuer, and their domains
            // cannot be listed in advance.
            // The main frame stays on this page or Stripe; opened external links (terms, etc.) go to the browser.
            let isSubframe = navigationAction.targetFrame.map { !$0.isMainFrame } ?? false
            if AccountStripeFormView.allowsNavigation(to: url) || (isSubframe && url?.scheme == "https") {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if let url, url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        }

        /// `target=_blank` links (Stripe terms, privacy) open in the system browser, not in a new window of the form.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, url.scheme == "https" { NSWorkspace.shared.open(url) }
            return nil
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            // WebKit exposes the handler to every frame, and subframes load card issuers' pages: only the main frame
            // may report form events.
            guard message.frameInfo.isMainFrame else {
                SlashVibeLog.log("account.form message dropped reason=subframe", category: .ui, level: .warning)
                return
            }
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready": onEvent(.ready)
            case "complete": onEvent(.complete)
            case "totals": onEvent(.totals(Self.totals(body)))
            case "error": onEvent(.error(body["message"] as? String ?? "unknown"))
            default: return
            }
        }

        static func totals(_ body: [String: Any]) -> Totals {
            func int(_ key: String) -> Int? { (body[key] as? NSNumber).map(\.intValue) }
            return Totals(currency: body["currency"] as? String, subtotal: int("subtotal"), tax: int("tax"),
                          total: int("total"), taxName: body["taxName"] as? String,
                          taxPercentage: (body["taxPercentage"] as? NSNumber)?.doubleValue,
                          taxReady: body["taxReady"] as? Bool ?? false)
        }
    }
}
