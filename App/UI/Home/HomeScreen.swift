import SearchCore
import SwiftUI
import UIKit

/// Home (Android ui/home/HomeScreen.kt + HomeViewModel.kt): the provider pill and account button,
/// the wordmark and tagline, "Try asking" suggestions, and the ask bar that starts a new thread.
struct HomeScreen: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var sharedQuestion = SharedQuestion.shared

    /// A fresh hand on each new Home, the same order while it lives.
    @State private var suggestions = HomeSuggestion.all.shuffled()
    @State private var choosingProvider = false
    /// Provider to sign in to once the switcher sheet has gone away.
    @State private var pendingSignIn: Provider?
    /// A question is being handed to the engine; further submits are ignored until it returns.
    @State private var submitting = false
    @State private var error: String?
    /// The question that failed to start, for Retry.
    @State private var failed: PendingAsk?
    @State private var keyboardVisible = false

    private static let tagline = "Answers from the live web, with sources."
    private static let genericError = "Couldn't start that search. Please try again."

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                header
                    .layoutPriority(1)
                GeometryReader { middle in
                    ScrollView {
                        VStack(spacing: 0) {
                            hero
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipped()
                            if !keyboardVisible {
                                suggestionList(count: geometry.size.height < 560 ? 3 : 4)
                                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                            }
                        }
                        .frame(minHeight: middle.size.height)
                    }
                }
                if let error {
                    ErrorNotice(message: error, actionLabel: "Retry", onAction: retry)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .transition(.opacity)
                        .layoutPriority(1)
                }
                AskBar(
                    placeholder: "Ask anything…",
                    defaultMode: app.settings.defaultMode,
                    shared: $sharedQuestion.text,
                    onSubmit: { query, mode, focus in ask(query, mode: mode, focus: focus) }
                )
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .layoutPriority(1)
            }
            .animation(.easeInOut(duration: 0.2), value: keyboardVisible)
            .animation(.easeInOut(duration: 0.2), value: error)
            .readableWidth()
        }
        .background(Palette.background.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-view")
        .sheet(isPresented: $choosingProvider, onDismiss: {
            if let provider = pendingSignIn {
                pendingSignIn = nil
                app.path.append(.addProvider(provider))
            }
        }) {
            ProviderSheet(
                providers: providerStatuses(app.authState),
                onSwitch: { provider in
                    choosingProvider = false
                    guard provider != app.activeProvider else { return }
                    let auth = app.container.auth
                    Task {
                        if let message = await switchProvider(auth, to: provider) { error = message }
                    }
                },
                onSignIn: { provider in
                    pendingSignIn = provider
                    choosingProvider = false
                }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
    }

    // The pill gives way (its label is cut short) so the account button always fits whole.
    private var header: some View {
        HStack(spacing: 8) {
            if let provider = app.activeProvider {
                ProviderPill(provider: provider) { choosingProvider = true }
                    .layoutPriority(0)
            }
            Spacer(minLength: 0)
            AccountButton()
                .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
    }

    /// Wordmark and tagline centred in whatever height is left; steps down as the keyboard takes room.
    private var hero: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 14) {
                AppWordmark(markSize: 36, textSize: 40)
                Text(Self.tagline)
                    .font(ShellFont.bodyMedium)
                    .foregroundStyle(Palette.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 20)
            AppWordmark(markSize: 24, textSize: 26)
                .padding(.vertical, 8)
            Color.clear.frame(height: 0)
        }
    }

    private func suggestionList(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Try asking")
                .font(ShellFont.labelMedium)
                .foregroundStyle(Palette.textSubtle)
                .padding(.horizontal, 24)
                .padding(.bottom, 4)
            ForEach(suggestions.prefix(count), id: \.self) { suggestion in
                Button {
                    ask(suggestion.text, mode: app.settings.defaultMode, focus: .web)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: suggestion.symbol)
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(Palette.textSubtle)
                            .frame(width: 18)
                        Text(suggestion.text)
                            .font(ShellFont.bodyMedium)
                            .foregroundStyle(Palette.textMuted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 11)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ShellPressStyle())
                .disabled(submitting)
                .accessibilityHint("Ask")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 4)
    }

    private func ask(_ text: String, mode: SearchMode, focus: Focus) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !submitting else { return }
        submitting = true
        error = nil
        failed = nil
        Task {
            let message = await app.askNew(question, mode: mode, focus: focus)
            submitting = false
            if let message {
                failed = PendingAsk(query: question, mode: mode, focus: focus)
                error = message.isEmpty ? Self.genericError : message
            }
        }
    }

    private func retry() {
        guard let failed else { return }
        ask(failed.query, mode: failed.mode, focus: failed.focus)
    }
}

private struct PendingAsk: Equatable {
    let query: String
    let mode: SearchMode
    let focus: Focus
}
