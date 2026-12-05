import SearchCore
import SwiftUI

/// Makes `provider` active. Returns the one message to show only when that failed and the active
/// provider is still unchanged; a sheet built before a sign-out then reflects the real state.
func switchProvider(_ auth: AuthRepository, to provider: Provider) async -> String? {
    let before = auth.state.value.activeProvider
    do {
        try await auth.switchTo(provider)
        return nil
    } catch {
        let after = auth.state.value.activeProvider
        if after != before { return nil }
        if let failure = error as? SearchError {
            if failure.kind == .unauthorized { return "\(provider.label) is no longer signed in." }
            if !failure.message.isEmpty { return failure.message }
        }
        return "Couldn't switch to \(provider.label). Try again."
    }
}

/// The active provider in Home's header: its mark, its label (cut short rather than pushing the
/// account button out) and a chevron. Opens the provider sheet.
struct ProviderPill: View {
    let provider: Provider
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                ProviderMonogram(provider: provider, size: 24)
                Text(provider.label)
                    .font(ShellFont.labelLarge)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textMuted)
                    .padding(.leading, 6)
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .frame(minHeight: 36)
            .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
            .contentShape(Capsule())
            .padding(.vertical, 4)
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityLabel("Searching with \(provider.label)")
        .accessibilityHint("Choose provider")
        .accessibilityIdentifier("provider-pill")
    }
}

/// "Search with": every provider, signed in or not. A signed-in one becomes active on a tap; one
/// that is not signed in opens its sign-in. Sized to its rows; scrolls when the window is short.
struct ProviderSheet: View {
    let providers: [ProviderStatus]
    let onSwitch: (Provider) -> Void
    let onSignIn: (Provider) -> Void

    @State private var contentHeight: CGFloat = 320

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Search with")
                    .font(ShellFont.titleLarge)
                    .foregroundStyle(Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                ForEach(providers) { status in
                    ProviderSheetRow(status: status) {
                        if status.session != nil { onSwitch(status.provider) } else { onSignIn(status.provider) }
                    }
                }
            }
            .padding(.top, 28)
            .padding(.bottom, 16)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: ProviderSheetHeightKey.self, value: proxy.size.height)
                }
            )
        }
        .onPreferenceChange(ProviderSheetHeightKey.self) { height in
            if height > 0 { contentHeight = height }
        }
        .background(Palette.surfaceRaised.ignoresSafeArea())
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
    }
}

private struct ProviderSheetHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ProviderSheetRow: View {
    let status: ProviderStatus
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ProviderMonogram(
                    provider: status.provider,
                    size: 32,
                    fill: status.active ? Palette.accent : Palette.surfaceSunken,
                    ink: status.active ? Palette.onAccent : Palette.textMuted
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.provider.label)
                        .font(ShellFont.bodyLarge)
                        .foregroundStyle(Palette.textPrimary)
                    Text(status.session.map(sessionLine) ?? "Not signed in")
                        .font(ShellFont.bodySmall)
                        .foregroundStyle(Palette.textMuted)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if status.active {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Palette.accent)
                } else if status.session == nil {
                    Text("Sign in")
                        .font(ShellFont.labelLarge)
                        .foregroundStyle(Palette.accent)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityAddTraits(status.active ? [.isSelected] : [])
        .accessibilityHint(status.session == nil ? "Sign in to \(status.provider.label)" : "")
        .accessibilityIdentifier("switch-\(status.provider.rawValue)")
    }
}
