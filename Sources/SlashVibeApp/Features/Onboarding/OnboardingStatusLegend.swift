import SwiftUI

/// The six board states in the board's own lamp colors, each with a short meaning.
struct OnboardingStatusLegend: View {
    @Environment(\.locale) private var interfaceLocale
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    private var states: [(name: String, meaning: String)] {
        [("WAITING", OnboardingCopy.statusWaiting), ("READY", OnboardingCopy.statusReady),
         ("WORKING", OnboardingCopy.statusWorking), ("ERROR", OnboardingCopy.statusError),
         ("UNKNOWN", OnboardingCopy.statusUnknown), ("IDLE", OnboardingCopy.statusIdle)]
    }

    var body: some View {
        let _ = interfaceLocale
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], alignment: .leading, spacing: n(24)) {
            ForEach(states, id: \.name) { state in
                HStack(spacing: n(10)) {
                    lamp(state.name)
                    Text(state.name).font(Typography.onboarding(size: 18, weight: .bold))
                        .foregroundStyle(color(state.name))
                    Text(state.meaning).font(Typography.onboarding(size: 18, weight: .light))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
        }
    }

    private func color(_ state: String) -> Color {
        switch state {
        case "WAITING": return Theme.Colors.boardWaiting
        case "READY": return Theme.Colors.boardReady
        case "WORKING": return Theme.Colors.boardWorking
        case "ERROR": return Theme.Colors.boardError
        case "UNKNOWN": return Theme.Colors.boardUnknown
        default: return Theme.Colors.boardIdle
        }
    }

    private func lamp(_ state: String) -> some View {
        let glow: Color = {
            switch state {
            case "WAITING": return Theme.Colors.boardWaiting
            case "READY": return Theme.Colors.boardReadyLamp
            case "WORKING": return Theme.Colors.boardWorking
            case "ERROR": return Theme.Colors.boardError
            default: return Theme.Colors.boardNeutralLamp
            }
        }()
        return ZStack {
            Circle().fill(glow.opacity(0.85)).frame(width: n(16), height: n(16)).blur(radius: n(5))
            Circle().fill(Color.white.opacity(0.9)).frame(width: n(6), height: n(6)).blur(radius: n(1.2))
        }
        .frame(width: n(16), height: n(16))
    }
}
