import AppKit
import SwiftUI

@MainActor
final class SVMenuHost: ObservableObject {
    enum Edge { case leading, trailing }

    struct Request: Identifiable {
        let id = UUID()
        /// Position of the trigger control in `nightCanvas` coordinates; for a context menu it is the mouse point (width and height 0).
        let anchor: CGRect
        let width: CGFloat
        let edge: Edge
        let label: String
        let content: AnyView
        /// Runs once when this request leaves the layer, whatever took it down: a click outside, Esc, its own close, or a newer request.
        var onDismiss: (() -> Void)? = nil
    }

    @Published private(set) var request: Request?

    func present(_ request: Request) {
        let replaced = self.request
        self.request = request
        if let replaced, replaced.id != request.id { replaced.onDismiss?() }
    }

    func dismiss() {
        let closed = request
        request = nil
        closed?.onDismiss?()
    }

    /// Takes the layer down only if it still shows this request, so a late close from an old popup cannot close a newer one.
    func dismiss(id: UUID) {
        guard request?.id == id else { return }
        dismiss()
    }

    func present(sections: [SVMenuSection], anchor: CGRect, width: CGFloat, edge: Edge, label: String) {
        present(anchor: anchor, width: width, edge: edge, label: label) { dismiss in
            SVMenuPanel(sections: sections, close: dismiss)
        }
    }

    /// Any popup content on the menu layer: `content` gets the close that takes down only this request.
    @discardableResult
    func present<Content: View>(anchor: CGRect, width: CGFloat, edge: Edge, label: String, onDismiss: (() -> Void)? = nil,
                                @ViewBuilder content: (_ dismiss: @escaping () -> Void) -> Content) -> UUID {
        var requestID: UUID?
        let view = content { [weak self] in
            if let requestID { self?.dismiss(id: requestID) }
        }
        let request = Request(anchor: anchor, width: width, edge: edge, label: label, content: AnyView(view), onDismiss: onDismiss)
        requestID = request.id
        present(request)
        return request.id
    }
}

private struct SVMenuHostKey: EnvironmentKey {
    static let defaultValue: SVMenuHost? = nil
}


extension EnvironmentValues {
    /// Injected by `AppCanvas`; nil outside the canvas (test host, standalone floating panels).
    var svMenuHost: SVMenuHost? {
        get { self[SVMenuHostKey.self] }
        set { self[SVMenuHostKey.self] = newValue }
    }
}
