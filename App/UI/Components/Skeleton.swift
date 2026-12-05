import SwiftUI

/// Shimmering placeholder block for loading states (Android ui/components/Skeleton.kt). Size it with
/// `.frame(…)`; a soft highlight band sweeps left to right, starting and ending off-block. Still
/// when Reduce Motion is on.
struct Skeleton: View {
    var cornerRadius: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period: TimeInterval = 1.3

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { context in
            GeometryReader { geometry in
                let width = geometry.size.width
                let band = max(width, geometry.size.height * 4) * 0.6
                let progress: CGFloat = reduceMotion
                    ? 0
                    : CGFloat(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period) / Self.period)
                ZStack(alignment: .leading) {
                    Palette.shimmerBase
                    LinearGradient(
                        colors: [Palette.shimmerBase, Palette.shimmerHighlight, Palette.shimmerBase],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: band)
                    .offset(x: -band * 1.5 + (width + 2 * band) * progress)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }
}
