import SearchCore
import SwiftUI

// Provider copy and small visuals shared by sign-in, Home and Settings
// (Android ui/components/ProviderText.kt, ProviderMark.kt and ui/settings/SessionCopy.kt).

extension Provider {
    /// The label with its indefinite article, for "Use an Exa API key" / "Use a Parallel API key".
    var withArticle: String {
        let vowel = label.lowercased().first.map { "aeiou".contains($0) } ?? false
        return (vowel ? "an " : "a ") + label
    }

    /// Host of `apiKeysURL` for link copy, e.g. "dashboard.exa.ai".
    var apiKeysHost: String { apiKeysURL.host ?? apiKeysURL.absoluteString }
}

/// Each provider once, in provider order: "Exa", "Exa and Brave Search", "Exa, Parallel and Brave Search".
func providerNames(_ providers: [Provider]) -> String {
    let labels = Provider.allCases.filter(providers.contains).map(\.label)
    guard labels.count > 1 else { return labels.joined() }
    return labels.dropLast().joined(separator: ", ") + " and " + labels[labels.count - 1]
}

/// The line under a signed-in provider's name: the account's name or e-mail, or the masked key.
/// A Parallel account never has a profile (its sign-in only hands the app an API key), so it says so.
func sessionLine(_ session: Session) -> String {
    switch session {
    case let .apiKey(_, keyPreview):
        return "API key \(keyPreview)"
    case let .account(provider, displayName, email, _):
        if let name = displayName?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        if let email = email?.trimmingCharacters(in: .whitespaces), !email.isEmpty { return email }
        return provider == .parallel
            ? "Uses the API key you picked at sign-in"
            : "Signed in with your \(provider.label) account"
    }
}

/// One entry of a provider list: `session` is nil when `provider` is not signed in; `active` gets new questions.
struct ProviderStatus: Identifiable, Equatable {
    let provider: Provider
    let session: Session?
    let active: Bool

    var id: Provider { provider }
}

/// Every provider, in order, with its session from `state` when it is signed in.
func providerStatuses(_ state: AuthState) -> [ProviderStatus] {
    let activeProvider = state.activeProvider
    return Provider.allCases.map { provider in
        let session = state.sessions.first { $0.provider == provider }
        return ProviderStatus(provider: provider, session: session, active: session != nil && activeProvider == provider)
    }
}

/// The Android type scale names used by the shell screens (Type.kt), in the app typeface.
enum ShellFont {
    static let titleLarge = Font.mono(19, .semibold, relativeTo: .title3)
    static let titleMedium = Font.mono(16, .medium, relativeTo: .headline)
    static let titleSmall = Font.mono(14, .medium, relativeTo: .subheadline)
    static let bodyLarge = Font.mono(15, .regular, relativeTo: .body)
    static let bodyMedium = Font.mono(13, .regular, relativeTo: .subheadline)
    static let bodySmall = Font.mono(12, .regular, relativeTo: .footnote)
    static let labelLarge = Font.mono(13, .medium, relativeTo: .subheadline)
    static let labelMedium = Font.mono(11, .medium, relativeTo: .caption)
}

/// Provider monogram with explicit colours (Android `ProviderMark(container:, content:)`); the
/// default is the soft accent tile used in headers and sheets.
struct ProviderMonogram: View {
    var provider: Provider
    var size: CGFloat
    var fill: Color = Palette.accentSoft
    var ink: Color = Palette.accent

    var body: some View {
        Text(provider.monogram)
            .font(.mono(size * 0.5, .semibold))
            .lineLimit(1)
            .foregroundStyle(ink)
            .frame(width: size, height: size)
            .background(fill, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One-pixel divider in the border colour.
struct ShellHairline: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle().fill(Palette.border).frame(height: 1 / max(displayScale, 1))
    }
}

/// Quiet press feedback for the shell's custom buttons: dims while held.
struct ShellPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
