import CoreText
import SearchCore
import SwiftUI
import UIKit

/// Design tokens carried over from the Android `AppColors` (ui/theme/Color.kt). Every colour adapts to
/// light/dark; screens use these instead of hard-coded colours.
enum Palette {
    /// Page background.
    static let background = dynamic(0xFBFBF8, 0x111212)
    /// Cards, the ask bar, chips, sheets.
    static let surfaceRaised = dynamic(0xFFFFFF, 0x1C1D1D)
    /// Recessed areas: code blocks, pressed rows, skeleton base.
    static let surfaceSunken = dynamic(0xF2F2EE, 0x181919)
    /// Hairline borders and dividers.
    static let border = dynamic(0xE6E5DF, 0x2A2C2C)
    /// Borders that must read clearly: focused fields, outlined buttons.
    static let borderStrong = dynamic(0xCFCEC6, 0x3B3E3E)
    static let textPrimary = dynamic(0x15171A, 0xECECE9)
    static let textMuted = dynamic(0x5F6368, 0x9DA0A0)
    static let textSubtle = dynamic(0x6A6E72, 0x838787)
    /// The single accent: links, citations, the send button, selection.
    static let accent = dynamic(0x1F40ED, 0x91A4FF)
    /// Content drawn on `accent`.
    static let onAccent = dynamic(0xFFFFFF, 0x111212)
    /// Selected chips, citation pills.
    static let accentSoft = dynamic(0xE8ECFE, 0x1C2347)
    static let danger = dynamic(0xCC2A1F, 0xFF7A70)
    static let dangerSoft = dynamic(0xFCEDEB, 0x2E1A18)
    static let shimmerBase = dynamic(0xEDECE7, 0x1A1B1B)
    static let shimmerHighlight = dynamic(0xF8F8F5, 0x262828)
    /// Primary filled button ("Continue with …"): near-black in light, near-white in dark.
    static let inverseSurface = dynamic(0x15171A, 0xECECE9)
    static let onInverseSurface = dynamic(0xFFFFFF, 0x111212)

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

/// JetBrains Mono NL (Nerd Fonts Mono build), the Android app's only typeface, bundled under App/Fonts.
enum AppFonts {
    static func register() {
        for name in ["jetbrains_mono_regular", "jetbrains_mono_medium", "jetbrains_mono_semibold", "jetbrains_mono_bold"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    static func postScriptName(_ weight: Font.Weight) -> String {
        switch weight {
        case .bold, .heavy, .black: return "JetBrainsMonoNLNFM-Bold"
        case .semibold: return "JetBrainsMonoNLNFM-SemiBold"
        case .medium: return "JetBrainsMonoNLNFM-Medium"
        default: return "JetBrainsMonoNLNFM-Regular"
        }
    }
}

extension Font {
    /// The app typeface at `size` points, scaling with Dynamic Type relative to `style`.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(AppFonts.postScriptName(weight), size: size, relativeTo: style)
    }

    /// Type scale (Android Type.kt equivalents).
    static let display = mono(34, .medium, relativeTo: .largeTitle)
    static let queryTitle = mono(26, .medium, relativeTo: .title)
    static let titleL = mono(20, .medium, relativeTo: .title2)
    static let titleM = mono(17, .medium, relativeTo: .headline)
    static let bodyL = mono(16, .regular, relativeTo: .body)
    static let bodyM = mono(14, .regular, relativeTo: .subheadline)
    static let label = mono(13, .medium, relativeTo: .footnote)
    static let caption = mono(12, .regular, relativeTo: .caption)
}

/// Corner radii (large radii, hairline borders).
enum Radius {
    static let card: CGFloat = 20
    static let tile: CGFloat = 22
    static let chip: CGFloat = 999
    static let mark: CGFloat = 10
}

/// The app's lens mark on an accent disc (same geometry as the Android AppMark / launcher icon).
struct AppMark: View {
    var size: CGFloat

    var body: some View {
        Canvas { context, canvasSize in
            let s = canvasSize.width / 64
            context.fill(Path(ellipseIn: CGRect(origin: .zero, size: canvasSize)), with: .color(Palette.accent))
            var lens = Path()
            lens.addEllipse(in: CGRect(x: (29.6 - 11) * s, y: (29.6 - 11) * s, width: 22 * s, height: 22 * s))
            lens.move(to: CGPoint(x: 37.4 * s, y: 37.4 * s))
            lens.addLine(to: CGPoint(x: 45.4 * s, y: 45.4 * s))
            context.stroke(lens, with: .color(Palette.onAccent), style: StrokeStyle(lineWidth: 5.6 * s, lineCap: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Mark + lowercase "search" wordmark.
struct AppWordmark: View {
    var markSize: CGFloat = 56
    var textSize: CGFloat = 54

    var body: some View {
        HStack(spacing: markSize * 0.3) {
            AppMark(size: markSize)
            Text("search")
                .font(.mono(textSize, .medium, relativeTo: .largeTitle))
                .foregroundStyle(Palette.textPrimary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Search")
    }
}

/// Plain letter monogram for a provider (no provider logos are used).
struct ProviderMark: View {
    var provider: Provider
    var size: CGFloat = 40
    var selected = false

    var body: some View {
        Text(provider.monogram)
            .font(.mono(size * 0.45, .medium))
            .foregroundStyle(selected ? Palette.onAccent : Palette.textMuted)
            .frame(width: size, height: size)
            .background(selected ? Palette.accent : Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension View {
    /// Raised card: surface fill, hairline border, large radius.
    func card(radius: CGFloat = Radius.card) -> some View {
        background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Palette.border, lineWidth: 1))
    }

    /// Caps content at a comfortable reading width and centres it: wide iPad windows keep phone-like
    /// line lengths; on a phone the cap is never reached.
    func readableWidth(_ width: CGFloat = 680) -> some View {
        frame(maxWidth: width).frame(maxWidth: .infinity)
    }
}
