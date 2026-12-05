import SearchCore
import SwiftUI

/// The API-key route of the shown provider, in a sheet (Android ApiKeySheet): where its answers come
/// from, the key field (hidden by default, with paste and show/hide), a link to the provider's key
/// page, and Continue, which validates the key with the provider before storing it.
struct ApiKeySheet: View {
    @ObservedObject var model: SignInModel
    let onSubmit: () -> Void

    @Environment(\.openURL) private var openURL
    @FocusState private var focused: Bool
    @State private var visible = false

    private var provider: Provider { model.provider }
    private var busy: Bool { model.busy == .apiKey }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    ProviderMonogram(provider: provider, size: 28)
                    Text("Use \(provider.withArticle) API key")
                        .font(ShellFont.titleLarge)
                        .foregroundStyle(Palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
                Text(blurb)
                    .font(ShellFont.bodyMedium)
                    .foregroundStyle(Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)

                field.padding(.top, 20)

                if let error = model.keyError {
                    Text(error)
                        .font(ShellFont.bodySmall)
                        .foregroundStyle(Palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .accessibilityIdentifier("apikey-error")
                }

                Button {
                    openURL(provider.apiKeysURL)
                } label: {
                    HStack(spacing: 6) {
                        Text("Get a key at \(provider.apiKeysHost)")
                            .font(ShellFont.labelLarge)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ShellPressStyle())
                .padding(.top, 4)
                .accessibilityIdentifier("apikey-link")

                Button(action: submit) {
                    HStack(spacing: 10) {
                        if busy {
                            ProgressView().controlSize(.small).tint(Palette.onAccent)
                            Text("Checking key…")
                        } else {
                            Text("Continue")
                        }
                    }
                    .font(ShellFont.titleSmall)
                    .foregroundStyle(Palette.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Capsule().fill(Palette.accent.opacity(busy ? 0.7 : 1)))
                    .contentShape(Capsule())
                }
                .buttonStyle(ShellPressStyle())
                .disabled(busy)
                .padding(.top, 12)
                .accessibilityIdentifier("apikey-submit")
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 24)
        }
        .background(Palette.surfaceRaised.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // The key check cannot be abandoned half-way; the sheet stays until it finishes.
        .interactiveDismissDisabled(busy)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
        }
    }

    private var keyBinding: Binding<String> {
        Binding(get: { model.key }, set: { model.onKeyChange($0) })
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("API key")
                .font(ShellFont.labelMedium)
                .foregroundStyle(model.keyError != nil ? Palette.danger : (focused ? Palette.accent : Palette.textMuted))
                .padding(.leading, 4)
            HStack(spacing: 4) {
                Group {
                    if visible {
                        TextField("Paste your key", text: keyBinding)
                    } else {
                        SecureField("Paste your key", text: keyBinding)
                    }
                }
                .font(ShellFont.bodyLarge)
                .foregroundStyle(Palette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focused)
                .disabled(busy)
                .onSubmit(submit)
                .accessibilityIdentifier("apikey-field")

                if model.key.isEmpty {
                    PasteButton(payloadType: String.self) { strings in
                        let pasted = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard !pasted.isEmpty else { return }
                        Task { @MainActor in model.onKeyChange(pasted) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.capsule)
                    .tint(Palette.accent)
                    .disabled(busy)
                    .accessibilityIdentifier("apikey-paste")
                }
                Button {
                    visible.toggle()
                    focused = true
                } label: {
                    Image(systemName: visible ? "eye.slash" : "eye")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(Palette.textMuted)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ShellPressStyle())
                .accessibilityLabel(visible ? "Hide key" : "Show key")
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .frame(minHeight: 56)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: focused || model.keyError != nil ? 1.5 : 1)
            )
        }
    }

    private var borderColor: Color {
        if model.keyError != nil { return Palette.danger }
        return focused ? Palette.accent : Palette.borderStrong
    }

    private func submit() {
        guard !busy else { return }
        onSubmit()
    }

    /// Where a pasted key's answers come from.
    private var blurb: String {
        let route: String
        switch provider {
        case .exa:
            route = "Answers stream from api.exa.ai and use this key's credits."
        case .parallel:
            route = "Answers stream from Parallel's Responses API at api.parallel.ai and use this key's credits."
        case .brave:
            route = "Answers come from api.search.brave.com: written answers when the key's plan includes Answers, otherwise the top search results."
        }
        return route + " The key is stored encrypted on this device."
    }
}
