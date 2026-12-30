import SwiftUI

/// Pages with speech controls share one monitor. A late disappearance must not stop the next page's checks.
struct PagePermissionPolling: ViewModifier {
    let permissions: OnboardingPermissionMonitor
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { permissions.startPolling(owner: owner) }
            .onDisappear { permissions.stopPolling(owner: owner) }
    }
}
