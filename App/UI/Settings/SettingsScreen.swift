import SearchCore
import SwiftUI
import UIKit

/// Providers, the active provider's answer route, appearance, default search mode, history and
/// about (Android ui/settings/SettingsScreen.kt).
struct SettingsScreen: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var library: ThreadListModel

    /// The provider whose sign-out waits for confirmation.
    @State private var confirmSignOut: Provider?
    /// The provider whose "Save history" switch was turned off and waits for confirmation.
    @State private var stopSavingAsked: Provider?
    @State private var confirmClear = false
    /// The provider being signed out of; one sign-out runs at a time.
    @State private var signingOut: Provider?
    @State private var notice: String?
    @State private var noticeTask: Task<Void, Never>?

    var body: some View {
        let providers = providerStatuses(app.authState)
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                SettingsSection("Providers") {
                    ForEach(Array(providers.enumerated()), id: \.element.id) { index, status in
                        if index > 0 { RowDivider() }
                        ProviderRow(
                            status: status,
                            signingOut: signingOut == status.provider,
                            signOutEnabled: signingOut == nil,
                            onSelect: { switchTo(status.provider) },
                            onSignOut: { confirmSignOut = status.provider },
                            onSignIn: { app.path.append(.addProvider(status.provider)) }
                        )
                        SaveHistoryRow(provider: status.provider, saved: savesHistory(status.provider))
                    }
                }

                if case let .signedIn(active, _) = app.authState {
                    SettingsSection("Answers") { RouteRow(route: ProviderAnswerRoute(session: active)) }
                }

                SettingsSection("Appearance") {
                    ThemeSelector(selected: app.settings.theme, onSelect: setTheme)
                        .padding(16)
                }

                SettingsSection("Default search mode") {
                    ForEach(Array(SearchMode.allCases.enumerated()), id: \.element) { index, mode in
                        if index > 0 { RowDivider() }
                        let selected = mode == app.settings.defaultMode
                        SettingRow(
                            symbol: mode.symbolName,
                            title: mode.label,
                            subtitle: mode.description,
                            selected: selected,
                            action: { setDefaultMode(mode) }
                        ) {
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Palette.accent)
                            }
                        }
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                        .accessibilityIdentifier("default-mode-\(mode.rawValue)")
                    }
                }

                SettingsSection("History") {
                    let count = library.threads.count
                    SettingRow(
                        symbol: "trash",
                        title: "Clear history",
                        subtitle: clearHistorySubtitle(count),
                        enabled: count != 0,
                        action: { confirmClear = true }
                    ) { EmptyView() }
                    .accessibilityIdentifier("clear-history")
                }

                SettingsSection("About") {
                    SettingRow(symbol: "info.circle", title: "Version", subtitle: nil) {
                        Text(Self.version)
                            .font(ShellFont.bodyMedium)
                            .foregroundStyle(Palette.textMuted)
                    }
                    .accessibilityElement(children: .combine)
                    RowDivider()
                    SettingRow(symbol: "doc.text", title: "Open-source licences", action: { app.path.append(.licences) }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Palette.textSubtle)
                    }
                    .accessibilityIdentifier("open-licences")
                }
            }
            .padding(.horizontal, 16)
            .readableWidth()
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .background(Palette.background.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-view")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Settings")
                    .font(ShellFont.titleLarge)
                    .foregroundStyle(Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .toolbarBackground(Palette.background, for: .navigationBar)
        .overlay(alignment: .bottom) { noticeView }
        .alert(
            confirmSignOut.map { "Sign out of \($0.label)?" } ?? "",
            isPresented: presenceBinding($confirmSignOut),
            presenting: confirmSignOut
        ) { provider in
            Button("Sign out", role: .destructive) { signOut(provider) }
            Button("Cancel", role: .cancel) {}
        } message: { provider in
            Text(signOutText(providers.first { $0.provider == provider }?.session))
        }
        .alert(
            stopSavingAsked.map { "Stop saving \($0.label) answers?" } ?? "",
            isPresented: presenceBinding($stopSavingAsked),
            presenting: stopSavingAsked
        ) { provider in
            Button("Stop saving", role: .destructive) { setSavesHistory(provider, false) }
            Button("Cancel", role: .cancel) {}
        } message: { provider in
            Text("Answers from \(provider.label) already saved on this device will be removed from the Library. "
                + "They stay on screen until you close the app.")
        }
        .alert("Clear history?", isPresented: $confirmClear) {
            Button("Clear history", role: .destructive) { clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every thread on this device will be deleted. This can't be undone.")
        }
    }

    // MARK: Actions

    private func savesHistory(_ provider: Provider) -> Binding<Bool> {
        Binding(
            get: { app.settings.savesHistory(provider) },
            // Turning saving on keeps the provider's answers from now on, at once; turning it off asks first.
            set: { save in
                if save { setSavesHistory(provider, true) } else { stopSavingAsked = provider }
            }
        )
    }

    private func setSavesHistory(_ provider: Provider, _ save: Bool) {
        app.updateSettings { settings in
            var updated = settings
            if save { updated.unsavedProviders.remove(provider) } else { updated.unsavedProviders.insert(provider) }
            return updated
        }
    }

    private func setTheme(_ theme: ThemeMode) {
        guard theme != app.settings.theme else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        app.updateSettings { settings in
            var updated = settings
            updated.theme = theme
            return updated
        }
    }

    private func setDefaultMode(_ mode: SearchMode) {
        app.updateSettings { settings in
            var updated = settings
            updated.defaultMode = mode
            return updated
        }
    }

    /// Makes `provider` the one new questions and Discover go to.
    private func switchTo(_ provider: Provider) {
        guard provider != app.activeProvider else { return }
        let auth = app.container.auth
        Task {
            if let message = await switchProvider(auth, to: provider) { show(message) }
        }
    }

    /// Signs out of `provider` only. When it was the active one and another provider stays signed
    /// in, the notice names the provider that answers from now on. Signing out of the last one needs
    /// no notice: the app goes back to the sign-in screen.
    private func signOut(_ provider: Provider) {
        guard signingOut == nil else { return }
        signingOut = provider
        let auth = app.container.auth
        Task {
            let wasActive = auth.state.value.activeProvider == provider
            await auth.signOut(provider)
            let next = auth.state.value.activeProvider
            signingOut = nil
            if wasActive, let next {
                show("Signed out of \(provider.label). Now searching with \(next.label).")
            }
        }
    }

    private func clearHistory() {
        let threads = app.container.threads
        Task {
            await threads.clear()
            show("History cleared")
        }
    }

    private func clearHistorySubtitle(_ count: Int) -> String {
        switch count {
        case 0: return "No threads on this device"
        case 1: return "Delete the 1 thread on this device"
        default: return "Delete all \(count) threads on this device"
        }
    }

    private func show(_ message: String) {
        noticeTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { notice = message }
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { notice = nil }
        }
    }

    @ViewBuilder private var noticeView: some View {
        if let notice {
            Text(notice)
                .font(ShellFont.bodyMedium)
                .foregroundStyle(Palette.onInverseSurface)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.inverseSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityIdentifier("settings-notice")
                .onTapGesture { withAnimation { self.notice = nil } }
                .onAppear { UIAccessibility.post(notification: .announcement, argument: notice) }
                .onChange(of: self.notice) { message in
                    if let message { UIAccessibility.post(notification: .announcement, argument: message) }
                }
                .accessibilityAction(named: "Dismiss message") { withAnimation { self.notice = nil } }
        }
    }

    private static let version: String = {
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(name) (\(build))"
    }()
}

/// `true` while `value` is non-nil; setting `false` clears it (alert dismissal).
private func presenceBinding<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}

// MARK: - Rows

/// Heading plus a raised card holding the section's rows.
private struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(ShellFont.labelMedium)
                .foregroundStyle(Palette.textMuted)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
        }
    }
}

private struct RowDivider: View {
    var body: some View {
        ShellHairline().padding(.leading, 16)
    }
}

/// Icon, title, optional subtitle and trailing content; tappable when it has an action.
private struct SettingRow<Trailing: View>: View {
    let symbol: String
    let title: String
    var subtitle: String?
    var enabled = true
    var selected = false
    var action: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing

    init(symbol: String, title: String, subtitle: String? = nil, enabled: Bool = true, selected: Bool = false,
         action: (() -> Void)? = nil, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
        self.enabled = enabled
        self.selected = selected
        self.action = action
        self.trailing = trailing
    }

    var body: some View {
        if let action {
            Button(action: action) { content }
                .buttonStyle(ShellPressStyle())
                .disabled(!enabled)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(selected ? Palette.accent : Palette.textMuted)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ShellFont.bodyLarge)
                    .foregroundStyle(Palette.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(ShellFont.bodySmall)
                        .foregroundStyle(Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .opacity(enabled ? 1 : 0.45)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

/// One provider. Signed in: its session line, tappable to make it the active one, and Sign out.
/// Not signed in: the whole row opens its sign-in.
private struct ProviderRow: View {
    let status: ProviderStatus
    let signingOut: Bool
    let signOutEnabled: Bool
    let onSelect: () -> Void
    let onSignOut: () -> Void
    let onSignIn: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Selection is one control and Sign out its sibling, never a button nested inside a tappable row.
        Group {
            if typeSize > .xLarge {
                // Narrow for the text size: Sign out goes under the provider instead of squeezing its name.
                VStack(alignment: .leading, spacing: 0) {
                    selection
                    if status.session != nil { signOut.padding(.leading, 34) }
                }
            } else {
                HStack(spacing: 0) {
                    selection
                    if status.session != nil { signOut }
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .padding(.vertical, 8)
    }

    private var selection: some View {
        let active = status.active
        return Button(action: status.session != nil ? onSelect : onSignIn) {
            HStack(spacing: 14) {
                ProviderMonogram(
                    provider: status.provider,
                    size: 32,
                    fill: active ? Palette.accent : Palette.surfaceSunken,
                    ink: active ? Palette.onAccent : Palette.textMuted
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(status.provider.label)
                            .font(ShellFont.bodyLarge)
                            .foregroundStyle(Palette.textPrimary)
                        if active {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                        }
                    }
                    Text(status.session.map(sessionLine) ?? "Not signed in")
                        .font(ShellFont.bodySmall)
                        .foregroundStyle(Palette.textMuted)
                        .lineLimit(3)
                    if status.session == nil {
                        Text("Sign in")
                            .font(ShellFont.labelLarge)
                            .foregroundStyle(Palette.accent)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .accessibilityHint(status.session == nil ? "Sign in to \(status.provider.label)" : "")
        .accessibilityIdentifier("settings-provider-\(status.provider.rawValue)")
    }

    private var signOut: some View {
        Button(action: onSignOut) {
            HStack(spacing: 8) {
                if signingOut {
                    ProgressView().controlSize(.small).tint(Palette.textMuted)
                }
                Text("Sign out")
                    .font(ShellFont.labelLarge)
                    .foregroundStyle(Palette.danger.opacity(signOutEnabled ? 1 : 0.45))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShellPressStyle())
        .disabled(!signOutEnabled)
        .accessibilityLabel("Sign out of \(status.provider.label)")
        .accessibilityIdentifier("signout-\(status.provider.rawValue)")
    }
}

/// A provider's "Save history" switch, indented under its name.
private struct SaveHistoryRow: View {
    let provider: Provider
    let saved: Binding<Bool>

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Save history")
                    .font(ShellFont.bodyMedium)
                    .foregroundStyle(Palette.textPrimary)
                Text(saved.wrappedValue ? "Answers are kept in the Library" : "Answers are shown but not kept")
                    .font(ShellFont.bodySmall)
                    .foregroundStyle(Palette.textMuted)
                if provider == .brave {
                    Text("Brave's API terms allow keeping results only on a plan with storage rights.")
                        .font(ShellFont.bodySmall)
                        .foregroundStyle(Palette.textSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The whole row toggles, as on Android; VoiceOver uses the switch, which carries the label.
            .contentShape(Rectangle())
            .onTapGesture { saved.wrappedValue.toggle() }
            .accessibilityHidden(true)
            Toggle("Save \(provider.label) history", isOn: saved)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: Palette.accent))
                .accessibilityHint(saved.wrappedValue ? "Answers are kept in the Library" : "Answers are shown but not kept")
                .accessibilityIdentifier("save-history-\(provider.rawValue)")
        }
        .padding(.leading, 62)
        .padding(.trailing, 16)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .frame(minHeight: 48)
    }
}

/// Where the active provider sends questions.
private struct RouteRow: View {
    let route: ProviderAnswerRoute

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: route.symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(Palette.accent)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(route.title)
                    .font(ShellFont.titleSmall)
                    .foregroundStyle(Palette.textPrimary)
                Text(route.explanation)
                    .font(ShellFont.bodySmall)
                    .foregroundStyle(Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .accessibilityElement(children: .combine)
    }
}

/// System / Light / Dark as one outlined segmented row (Android ThemeSelector): each segment shows
/// its icon when all three have room for the widest label with one, the words alone otherwise.
private struct ThemeSelector: View {
    let selected: ThemeMode
    let onSelect: (ThemeMode) -> Void

    private static let options: [(mode: ThemeMode, label: String, symbol: String)] = [
        (.system, "System", "circle.lefthalf.filled"),
        (.light, "Light", "sun.max"),
        (.dark, "Dark", "moon"),
    ]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(icons: true)
            row(icons: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("theme-picker")
    }

    private func row(icons: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(Self.options.enumerated()), id: \.offset) { index, option in
                if index > 0 { Rectangle().fill(Palette.borderStrong).frame(width: 1) }
                segment(option.mode, label: option.label, symbol: icons ? option.symbol : nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1))
    }

    private func segment(_ mode: ThemeMode, label: String, symbol: String?) -> some View {
        let isSelected = mode == selected
        return Button { onSelect(mode) } label: {
            HStack(spacing: 8) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .regular))
                        .accessibilityHidden(true)
                }
                // Every segment is as wide as the widest label, so the fit check covers all three.
                ZStack {
                    Text("System").hidden()
                    Text(label)
                }
                .font(ShellFont.labelLarge)
                .lineLimit(1)
                .minimumScaleFactor(symbol == nil ? 0.7 : 1)
            }
            .foregroundStyle(isSelected ? Palette.accent : Palette.textMuted)
            .padding(.horizontal, symbol == nil ? 4 : 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isSelected ? Palette.accentSoft : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
