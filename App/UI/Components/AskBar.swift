import SearchCore
import SwiftUI

extension SearchMode {
    /// SF Symbol for the mode, shared by the ask bar and any screen that shows the mode.
    var symbolName: String {
        switch self {
        case .fast: return "bolt"
        case .search: return "magnifyingglass"
        case .pro: return "sparkles"
        case .research: return "doc.text.magnifyingglass"
        }
    }
}

extension Focus {
    /// SF Symbol for the search focus.
    var symbolName: String {
        switch self {
        case .web: return "globe"
        case .academic: return "graduationcap"
        case .news: return "newspaper"
        case .social: return "bubble.left.and.bubble.right"
        case .code: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

/// Rounded ask field with mode and focus pickers and a send / stop button (Android
/// ui/components/AskBar.kt). It owns its text: a submit hands the trimmed question over and clears
/// the field. Return sends; the field grows to six lines.
struct AskBar: View {
    private let placeholder: String
    private let defaultMode: SearchMode
    private let defaultFocus: Focus
    private let isStreaming: Bool
    private let onSubmit: (String, SearchMode, Focus) -> Void
    private let onStop: (() -> Void)?
    /// Text from another app to add to the field; set back to nil once taken.
    private let shared: Binding<String?>

    @State private var text = ""
    @State private var lastText = ""
    @State private var mode: SearchMode
    @State private var focus: Focus
    @FocusState private var fieldFocused: Bool

    init(placeholder: String, defaultMode: SearchMode, defaultFocus: Focus = .web, isStreaming: Bool = false,
         shared: Binding<String?> = .constant(nil),
         onSubmit: @escaping (String, SearchMode, Focus) -> Void, onStop: (() -> Void)? = nil) {
        self.placeholder = placeholder
        self.defaultMode = defaultMode
        self.defaultFocus = defaultFocus
        self.isStreaming = isStreaming
        self.onSubmit = onSubmit
        self.onStop = onStop
        self.shared = shared
        _mode = State(initialValue: defaultMode)
        _focus = State(initialValue: defaultFocus)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSubmit: Bool { !trimmed.isEmpty && !isStreaming }
    private var showsStop: Bool { isStreaming && onStop != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundColor(Palette.textSubtle), axis: .vertical)
                .lineLimit(1...6)
                .font(.bodyL)
                .foregroundStyle(Palette.textPrimary)
                .tint(Palette.accent)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.send)
                .focused($fieldFocused)
                .frame(minHeight: 24)
                .padding(.trailing, 8)
                .accessibilityIdentifier("ask-field")
                .onChange(of: text) { newValue in
                    // A vertical field takes Return as a newline: treat it as Send, as on Android,
                    // but leave pasted text that ends with a new line in the field.
                    if Self.isReturn(newValue, after: lastText) {
                        text = String(newValue.dropLast())
                        submit()
                    } else {
                        lastText = newValue
                    }
                }

            HStack(spacing: 6) {
                modeMenu
                focusMenu
                Spacer(minLength: 8)
                sendStopButton
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(fieldFocused ? Palette.borderStrong : Palette.border, lineWidth: 1)
        )
        // Empty card space belongs to the text field; the chips and the button still win.
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture { fieldFocused = true }
        .onAppear { takeShared(shared.wrappedValue) }
        .onChange(of: shared.wrappedValue) { newValue in takeShared(newValue) }
        .onChange(of: defaultMode) { newValue in mode = newValue }
        .onChange(of: defaultFocus) { newValue in focus = newValue }
        .animation(.easeInOut(duration: 0.18), value: showsStop)
        .animation(.easeInOut(duration: 0.18), value: canSubmit)
    }

    private func takeShared(_ question: String?) {
        guard let question else { return }
        text = SharedText.adding(question, to: text)
        shared.wrappedValue = nil
    }

    /// Return adds one new line at the end, sometimes together with the correction of the word before it.
    static func isReturn(_ new: String, after old: String) -> Bool {
        guard new.hasSuffix("\n") else { return false }
        let body = new.dropLast()
        if body == old { return true }
        guard let last = old.last, !last.isWhitespace else { return false }
        let word = old.lastIndex(where: \.isWhitespace).map(old.index(after:)) ?? old.startIndex
        let kept = old[..<word]
        return body.hasPrefix(kept) && body.count <= old.count + 12 && !body.dropFirst(kept.count).contains("\n")
    }

    private func submit() {
        guard canSubmit else { return }
        let question = trimmed
        text = ""
        lastText = ""
        fieldFocused = false
        onSubmit(question, mode, focus)
    }

    // MARK: Pickers

    private var modeMenu: some View {
        Menu {
            Section("Search mode") {
                ForEach(SearchMode.allCases) { option in
                    Button {
                        mode = option
                    } label: {
                        Label {
                            Text(option.label)
                            Text(option.description)
                        } icon: {
                            Image(systemName: option == mode ? "checkmark" : option.symbolName)
                        }
                    }
                }
            }
        } label: {
            AskPickerChip(symbol: mode.symbolName, label: mode.label)
        }
        .accessibilityLabel("Search mode: \(mode.label)")
        .accessibilityIdentifier("mode-menu")
    }

    private var focusMenu: some View {
        Menu {
            Section("Focus") {
                ForEach(Focus.allCases) { option in
                    Button {
                        focus = option
                    } label: {
                        Label(option.label, systemImage: option == focus ? "checkmark" : option.symbolName)
                    }
                }
            }
        } label: {
            AskPickerChip(symbol: focus.symbolName, label: focus == .web ? nil : focus.label)
        }
        .accessibilityLabel("Focus: \(focus.label)")
        .accessibilityIdentifier("focus-menu")
    }

    // MARK: Send / stop

    @ViewBuilder private var sendStopButton: some View {
        if showsStop {
            Button {
                onStop?()
            } label: {
                AskRoundIcon(symbol: "stop.fill", size: 15, fill: Palette.textPrimary, tint: Palette.onAccent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
            .accessibilityIdentifier("ask-stop")
            .transition(.scale(scale: 0.8).combined(with: .opacity))
        } else {
            Button(action: submit) {
                AskRoundIcon(
                    symbol: "arrow.up",
                    size: 17,
                    fill: canSubmit ? Palette.accent : Palette.surfaceSunken,
                    tint: canSubmit ? Palette.onAccent : Palette.textSubtle
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .accessibilityLabel("Send")
            .accessibilityIdentifier("ask-send")
            .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }
}

/// Outlined capsule with an icon and an optional label + chevron.
private struct AskPickerChip: View {
    let symbol: String
    let label: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Palette.textMuted)
            if let label {
                Text(label)
                    .font(.label)
                    .foregroundStyle(Palette.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textSubtle)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, label == nil ? 10 : 9)
        .frame(minHeight: 34)
        .overlay(Capsule().stroke(Palette.border, lineWidth: 1))
        .contentShape(Capsule())
        .frame(minHeight: 44)
    }
}

/// The 36pt round send / stop face inside a 44pt touch target.
private struct AskRoundIcon: View {
    let symbol: String
    let size: CGFloat
    let fill: Color
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 36, height: 36)
            .background(fill, in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}
