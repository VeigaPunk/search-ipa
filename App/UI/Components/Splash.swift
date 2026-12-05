import SwiftUI

/// Shown while the stored sessions are restored: the wordmark on the page background, matching
/// the launch screen so the hand-over is seamless.
struct Splash: View {
    var body: some View {
        ZStack {
            Palette.background.ignoresSafeArea()
            AppWordmark(markSize: 40, textSize: 40)
        }
        .accessibilityIdentifier("splash")
    }
}
