import SwiftUI
import ClarcCore

/// Animated pulse-ring indicator with rings that ripple outward.
struct PulseRingView: View {
    private let size: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var animated = false

    var body: some View {
        ZStack {
            Circle()
                .fill(ClaudeTheme.accent)
                .frame(width: 6, height: 6)

            // Ripple rings
            if !reduceMotion {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .strokeBorder(ClaudeTheme.accent, lineWidth: 1.5)
                        .frame(width: size, height: size)
                        .scaleEffect(animated ? 1.0 : 0.4)
                        .opacity(animated ? 0 : 0.5)
                        .animation(
                            .easeOut(duration: 3.0)
                                .repeatForever(autoreverses: false)
                                .delay(Double(index)),
                            value: animated
                        )
                }
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            // Reset and restart every time the view becomes visible.
            // In a non-lazy ScrollView, onAppear fires each time the view scrolls into the viewport.
            // Resetting animated here ensures the ripple animation restarts cleanly rather than
            // staying frozen in the paused state it was in when it scrolled off-screen.
            animated = false
            DispatchQueue.main.async { animated = true }
        }
    }
}
