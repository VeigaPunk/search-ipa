import SearchCore
import SwiftUI

/// The first screen a new user sees (Android ui/auth/SignInScreen.kt): the wordmark and value line,
/// a choice of provider, then that provider's routes: account buttons (when it has account sign-in)
/// and the API-key route in a sheet. While a device sign-in waits for the user, its code stands in
/// for that provider's routes.
struct SignInScreen: View {
    @EnvironmentObject private var app: AppModel
    @StateObject private var model = SignInModel()

    var body: some View {
        // The app's auth state replaces this screen once a sign-in succeeds.
        SignInFlow(model: model, adding: false, onSignedIn: { _ in })
            .background(Palette.background.ignoresSafeArea())
    }
}

/// The same sign-in for one more provider while signed in: the provider from the route preselected.
/// Pops once a sign-in started here succeeds; the others stay signed in.
struct AddProviderScreen: View {
    let provider: Provider
    @EnvironmentObject private var app: AppModel
    @StateObject private var model: SignInModel
    @Environment(\.dismiss) private var dismiss

    init(provider: Provider) {
        self.provider = provider
        _model = StateObject(wrappedValue: SignInModel(provider: provider))
    }

    var body: some View {
        SignInFlow(model: model, adding: true, onSignedIn: { _ in dismiss() })
            .background(Palette.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Add a provider")
                        .font(ShellFont.titleLarge)
                        .foregroundStyle(Palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .toolbarBackground(Palette.background, for: .navigationBar)
            // Leaving (Back) stops a sign-in still waiting on the provider's page. Keyed on the path,
            // not on disappearing: the web sign-in sheet covering this screen must not cancel it.
            .onChange(of: app.path) { path in
                if !path.contains(.addProvider(provider)) { model.cancelAccountSignIn() }
            }
    }
}

/// Shared body of both screens: content plus the key sheet.
private struct SignInFlow: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: SignInModel
    let adding: Bool
    let onSignedIn: (Provider) -> Void

    var body: some View {
        SignInContent(
            model: model,
            adding: adding,
            waiting: app.deviceSignIn,
            onAccount: { method in
                model.signInWithAccount(method, auth: app.container.auth, presenter: app.container.presenter, onSignedIn: onSignedIn)
            },
            onOpenPage: { url in
                let presenter = app.container.presenter
                Task { await presenter.open(url) }
            }
        )
        .sheet(isPresented: $model.keySheetOpen, onDismiss: { model.keySheetClosed() }) {
            ApiKeySheet(model: model, onSubmit: {
                model.signInWithKey(auth: app.container.auth, onSignedIn: onSignedIn)
            })
        }
    }
}

private struct SignInContent: View {
    @ObservedObject var model: SignInModel
    let adding: Bool
    let waiting: DeviceSignIn?
    let onAccount: (SignInMethod) -> Void
    let onOpenPage: (URL) -> Void

    private var enabled: Bool { model.busy == nil }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 24)
                    if adding {
                        Text("You stay signed in to the others. Switch between them from Home or Settings.")
                            .font(ShellFont.bodyMedium)
                            .foregroundStyle(Palette.textMuted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                            .padding(.bottom, 24)
                        Spacer(minLength: 0)
                    } else {
                        Spacer(minLength: 0)
                        hero
                        Spacer(minLength: 0)
                    }
                    choice
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }

    private var hero: some View {
        VStack(spacing: 20) {
            AppWordmark(markSize: 44, textSize: 48)
                .accessibilityAddTraits(.isHeader)
            Text("Ask anything. Get answers built from the best of the web.")
                .font(ShellFont.titleMedium)
                .foregroundStyle(Palette.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .padding(.vertical, 40)
    }

    private var choice: some View {
        VStack(spacing: 0) {
            if let message = model.error {
                ErrorNotice(message: message, actionLabel: "Dismiss", onAction: { model.dismissError() })
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
            Text("Search with")
                .font(ShellFont.labelMedium)
                .foregroundStyle(Palette.textMuted)
                .padding(.bottom, 10)
            ProviderPicker(selected: model.provider, enabled: enabled, onSelect: { model.chooseProvider($0) })
                .padding(.bottom, 24)
            // Every provider's routes are laid out, only the selected one shown: switching providers
            // never moves the picker (or the hero) under the user's finger.
            ZStack(alignment: .top) {
                ForEach(Provider.allCases) { shown in
                    let visible = shown == model.provider
                    Group {
                        if let waiting, waiting.provider == shown {
                            DeviceWaitingPanel(waiting: waiting, onOpenPage: onOpenPage, onCancel: { model.cancelAccountSignIn() })
                        } else {
                            ProviderRoutes(
                                provider: shown,
                                busy: model.busy,
                                enabled: enabled,
                                onAccount: onAccount,
                                onApiKey: { model.openKeySheet() }
                            )
                        }
                    }
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                }
            }
        }
        .frame(maxWidth: 440)
        .padding(.bottom, 12)
        .animation(.easeInOut(duration: 0.2), value: model.error)
    }
}

/// One tile per provider, side by side, equal widths and heights.
private struct ProviderPicker: View {
    let selected: Provider
    let enabled: Bool
    let onSelect: (Provider) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Provider.allCases) { provider in
                ProviderOption(provider: provider, selected: provider == selected, enabled: enabled) {
                    onSelect(provider)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ProviderOption: View {
    let provider: Provider
    let selected: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: action) {
            VStack(spacing: 8) {
                ProviderMonogram(
                    provider: provider,
                    size: 32,
                    fill: selected ? Palette.accent : Palette.surfaceSunken,
                    ink: selected ? Palette.onAccent : Palette.textMuted
                )
                Text(provider.label)
                    .font(ShellFont.labelLarge)
                    .foregroundStyle(selected ? Palette.textPrimary : Palette.textMuted)
                    .multilineTextAlignment(.center)
                    // A single word never splits ("Parall/el"): it shrinks to fit instead. Two words may wrap.
                    .lineLimit(provider.label.contains(" ") ? 2 : 1)
                    .minimumScaleFactor(0.5)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(selected ? Palette.surfaceRaised : Color.clear, in: shape)
            .overlay(shape.strokeBorder(selected ? Palette.accent : Palette.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(shape)
        }
        .buttonStyle(ShellPressStyle())
        .disabled(!enabled)
        .opacity(enabled || selected ? 1 : 0.5)
        .accessibilityLabel(provider.label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("provider-tile-\(provider.rawValue)")
    }
}

/// `provider`'s account buttons (if any), its note, and its API-key route.
private struct ProviderRoutes: View {
    let provider: Provider
    let busy: SignInMethod?
    let enabled: Bool
    let onAccount: (SignInMethod) -> Void
    let onApiKey: () -> Void

    private var keyLabel: String { "Use \(provider.withArticle) API key" }

    var body: some View {
        let methods = SignInMethod.accountMethods(provider)
        VStack(spacing: 0) {
            ForEach(Array(methods.enumerated()), id: \.offset) { index, method in
                accountButton(method, filled: index == 0)
                    .padding(.top, index > 0 ? 12 : 0)
                    .accessibilityIdentifier(index == 0 ? "account-signin" : "account-signin-\(index + 1)")
            }
            // Without account sign-in the key is the only route, so it takes the primary button.
            if methods.isEmpty {
                PillButton(label: keyLabel, filled: true, enabled: enabled, loading: busy == .apiKey, action: onApiKey) {
                    Image(systemName: "key.horizontal").font(.system(size: 17, weight: .medium))
                }
                .accessibilityIdentifier("apikey-route")
            }

            Text(signInNote)
                .font(ShellFont.bodySmall)
                .foregroundStyle(Palette.textSubtle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.top, 14)

            if !methods.isEmpty {
                HStack(spacing: 12) {
                    ShellHairline()
                    Text("or")
                        .font(ShellFont.labelMedium)
                        .foregroundStyle(Palette.textSubtle)
                    ShellHairline()
                }
                .padding(.vertical, 20)

                Button(action: onApiKey) {
                    HStack(spacing: 8) {
                        ZStack {
                            if busy == .apiKey {
                                ProgressView().controlSize(.small).tint(Palette.textPrimary)
                            } else {
                                Image(systemName: "key.horizontal").font(.system(size: 15, weight: .medium))
                            }
                        }
                        .frame(width: 18, height: 18)
                        Text(keyLabel)
                            .font(ShellFont.labelLarge)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(Palette.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Capsule())
                }
                .buttonStyle(ShellPressStyle())
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.5)
                .accessibilityIdentifier("apikey-route")
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// The quiet line under a provider's routes: what its account button does, or why there is none.
    private var signInNote: String {
        switch provider {
        case .exa: return "Both open Exa's sign-in page, where you can also create a free account."
        case .parallel: return "Opens Parallel's page, where you sign in and give this app an API key."
        case .brave: return "Brave Search offers no account sign-in, only API keys."
        }
    }

    private func accountButton(_ method: SignInMethod, filled: Bool) -> some View {
        let label: String
        switch method {
        case .google: label = "Continue with Google"
        case .email: label = "Continue with email"
        default: label = "Continue with \(provider.label)"
        }
        return PillButton(label: label, filled: filled, enabled: enabled, loading: busy == method, action: { onAccount(method) }) {
            switch method {
            case .google:
                Text("G").font(.system(size: 17, weight: .bold))
            case .email:
                Image(systemName: "envelope").font(.system(size: 16, weight: .medium))
            default:
                ProviderMonogram(
                    provider: provider,
                    size: 20,
                    fill: filled ? Palette.background : Palette.accentSoft,
                    ink: filled ? Palette.textPrimary : Palette.accent
                )
            }
        }
    }
}

/// Stands in for the provider's routes while its page waits for the user: what to do there, the
/// code that page may ask for (large and selectable), a way back to the page, and Cancel.
private struct DeviceWaitingPanel: View {
    let waiting: DeviceSignIn
    let onOpenPage: (URL) -> Void
    let onCancel: () -> Void

    var body: some View {
        let label = waiting.provider.label
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).tint(Palette.textMuted)
                Text("Finish signing in on \(label)'s page.")
                    .font(ShellFont.titleSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)

            Text(waiting.userCode)
                .font(.mono(26, .medium, relativeTo: .title))
                .tracking(2)
                .monospacedDigit()
                .foregroundStyle(Palette.textPrimary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 18)
                .card(radius: 16)
                .padding(.top, 16)
                // Read out one character at a time, not as a word; the raw code is the value.
                .accessibilityLabel(codeReadout)
                .accessibilityValue(waiting.userCode)
                .accessibilityIdentifier("device-code")

            Text("Enter this code if \(label) asks for it.")
                .font(ShellFont.bodySmall)
                .foregroundStyle(Palette.textSubtle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.top, 10)

            PillButton(label: "Open \(label)'s page again", filled: false, enabled: true, loading: false, action: { onOpenPage(waiting.pageURL) }) {
                Image(systemName: "arrow.up.forward.square").font(.system(size: 17, weight: .regular))
            }
            .padding(.top, 20)
            .accessibilityIdentifier("device-open-page")

            Button(action: onCancel) {
                Text("Cancel")
                    .font(ShellFont.labelLarge)
                    .foregroundStyle(Palette.textPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Capsule())
            }
            .buttonStyle(ShellPressStyle())
            .padding(.top, 8)
            .accessibilityIdentifier("device-cancel")
        }
        .frame(maxWidth: .infinity)
    }

    private var codeReadout: String {
        let characters = waiting.userCode.filter { $0.isLetter || $0.isNumber }.map { String($0) }
        return "Code " + characters.joined(separator: " ")
    }
}

/// Full-width 52pt pill: `filled` is the inverse (text-colour) primary, otherwise a quiet outlined secondary.
private struct PillButton<Leading: View>: View {
    let label: String
    let filled: Bool
    let enabled: Bool
    let loading: Bool
    let action: () -> Void
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    if loading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(filled ? Palette.onInverseSurface : Palette.textPrimary)
                    } else {
                        leading()
                    }
                }
                .frame(width: 20, height: 20)
                Text(label)
                    .font(ShellFont.titleSmall)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(filled ? Palette.onInverseSurface : (enabled ? Palette.textPrimary : Palette.textMuted))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(
                Capsule().fill(filled ? Palette.inverseSurface.opacity(enabled ? 1 : 0.55) : Palette.surfaceRaised)
            )
            .overlay {
                if !filled { Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(ShellPressStyle())
        .disabled(!enabled)
    }
}
