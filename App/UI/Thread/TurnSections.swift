import SearchCore
import SwiftUI
import UIKit

/// Horizontal page margin shared by every section of a turn.
let threadPageMargin: CGFloat = 20

/// What a turn can ask the page to do.
struct ThreadTurnActions {
    var showSources: (Turn) -> Void
    /// Opens a link from the answer or a source (web links only; the page explains a refusal).
    var openLink: (String) -> Void
    /// Asks again: the picked provider, or the active one for nil.
    var retry: (Turn, Provider?) -> Void
    var copy: (Turn) -> Void
    var askRelated: (String) -> Void
}

/// One question and everything under it (Android ThreadPage row kinds, in order).
struct ThreadTurnView: View {
    let turn: Turn
    let index: Int
    let isLast: Bool
    /// A turn of this thread is streaming: retry, rewrite and related questions wait for it.
    let busy: Bool
    let settings: AppSettings
    /// Every signed-in provider, in `Provider.allCases` order.
    let signedIn: [Provider]
    let actions: ThreadTurnActions

    private var streaming: Bool { turn.status == .streaming }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if index > 0 {
                Rectangle().fill(Palette.border).frame(height: 0.5)
                    .padding(.horizontal, threadPageMargin)
                    .padding(.top, 28)
                    .padding(.bottom, 20)
            }
            ThreadQuestionTitle(query: turn.query)
            if streaming && turn.answer.isEmpty {
                ThreadProgressLine(message: turn.statusMessage)
            }
            if !turn.sources.isEmpty {
                ThreadSourcesSection(sources: turn.sources, onOpen: actions.openLink, onShowAll: { actions.showSources(turn) })
            }
            if !turn.answer.isEmpty {
                ThreadAnswerSection(turn: turn, onOpenLink: actions.openLink)
            } else if streaming {
                ThreadAnswerSkeleton()
            }
            let images = turn.sources.filter { !($0.image ?? "").isEmpty }
            if images.count >= 2 {
                ThreadImageStrip(sources: images, onOpen: actions.openLink)
            }
            switch turn.status {
            case .failed:
                ErrorNotice(
                    message: turn.error ?? "Something went wrong while answering.",
                    actionLabel: busy ? nil : "Retry",
                    onAction: { actions.retry(turn, nil) }
                )
                .padding(.horizontal, threadPageMargin)
                .padding(.top, 16)
                let others = signedIn.filter { $0 != turn.provider }
                if !busy && !others.isEmpty {
                    ThreadTryAnotherProvider(providers: others, settings: settings) { actions.retry(turn, $0) }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, threadPageMargin)
                }
            case .stopped:
                ThreadStoppedNote(canRetry: !busy) { actions.retry(turn, nil) }
            case .streaming, .complete:
                EmptyView()
            }
            if !streaming && !turn.answer.isEmpty {
                ThreadTurnFooter(
                    turn: turn,
                    settings: settings,
                    showRewrite: isLast,
                    canRewrite: !busy,
                    // With one provider there is nothing to pick.
                    rewriteWith: signedIn.count > 1 ? signedIn : [],
                    onRewrite: { actions.retry(turn, $0) },
                    onCopy: { actions.copy(turn) }
                )
            }
            if isLast && turn.status == .complete && !turn.related.isEmpty {
                ThreadRelatedSection(questions: turn.related, enabled: !busy, onAsk: actions.askRelated)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ThreadTurnView: Equatable {
    /// Actions are left out: they only reach the page's state, which outlives any one render.
    nonisolated static func == (lhs: ThreadTurnView, rhs: ThreadTurnView) -> Bool {
        lhs.turn == rhs.turn && lhs.index == rhs.index && lhs.isLast == rhs.isLast
            && lhs.busy == rhs.busy && lhs.settings == rhs.settings && lhs.signedIn == rhs.signedIn
    }
}

/// The question, set as the page title.
struct ThreadQuestionTitle: View {
    let query: String

    var body: some View {
        Text(query)
            .font(.queryTitle)
            .foregroundStyle(Palette.textPrimary)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, threadPageMargin)
            .padding(.top, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

/// "Searching the web…" with a spinner while nothing has been written yet.
struct ThreadProgressLine: View {
    let message: String?

    private var text: String {
        guard let message, !message.trimmingCharacters(in: .whitespaces).isEmpty else { return "Searching" }
        return message
    }

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.small)
                .tint(Palette.accent)
            ThreadShimmerText(text: text)
                .id(text)
                .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .bottom)), removal: .opacity))
        }
        .animation(.easeOut(duration: 0.22), value: text)
        .padding(.horizontal, threadPageMargin)
        .padding(.top, 18)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("answer-progress")
    }
}

/// Muted text with a brighter band sweeping across it every 1.6 s (Android ShimmerText). Still
/// when Reduce Motion is on.
private struct ThreadShimmerText: View {
    let text: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period: Double = 1.6

    var body: some View {
        let label = Text(text).font(.bodyM).lineLimit(1)
        label
            .foregroundStyle(Palette.textMuted)
            .overlay {
                if !reduceMotion {
                    TimelineView(.animation) { context in
                        let elapsed = context.date.timeIntervalSinceReferenceDate
                        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
                        GeometryReader { geometry in
                            let band = geometry.size.width * 0.45
                            LinearGradient(
                                colors: [Palette.textPrimary.opacity(0), Palette.textPrimary, Palette.textPrimary.opacity(0)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: band)
                            .offset(x: -band * 1.5 + (geometry.size.width + 2 * band) * phase)
                        }
                    }
                    .mask { label }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

/// Small icon + label above a section ("Sources", "Answer", "Related").
struct ThreadSectionHeader<Icon: View, Trailing: View>: View {
    let label: String
    let icon: Icon
    let trailing: Trailing

    init(_ label: String, @ViewBuilder icon: () -> Icon, @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.icon = icon()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 20, height: 20)
            Text(label)
                .font(.titleM)
                .foregroundStyle(Palette.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension ThreadSectionHeader where Trailing == EmptyView {
    init(_ label: String, @ViewBuilder icon: () -> Icon) {
        self.init(label, icon: icon) { EmptyView() }
    }
}

private func sectionSymbol(_ name: String) -> some View {
    Image(systemName: name)
        .font(.system(size: 16, weight: .regular))
        .foregroundStyle(Palette.textPrimary)
}

// MARK: - Sources

/// Most source cards shown inline; beyond this the last card becomes "+N more".
private let maxSourceCards = 4

/// "Sources" header and a horizontal row of compact cards; the header and the last card open the full list.
struct ThreadSourcesSection: View {
    let sources: [Source]
    let onOpen: (String) -> Void
    let onShowAll: () -> Void

    var body: some View {
        let inline = sources.count > maxSourceCards ? Array(sources.prefix(maxSourceCards - 1)) : sources
        let rest = Array(sources.dropFirst(inline.count))
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onShowAll) {
                ThreadSectionHeader("Sources") {
                    sectionSymbol("books.vertical")
                } trailing: {
                    Text("\(sources.count)")
                        .font(.caption)
                        .foregroundStyle(Palette.textSubtle)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows all sources")
            .accessibilityIdentifier("sources-header")
            .padding(.horizontal, threadPageMargin)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(inline.enumerated()), id: \.offset) { index, source in
                        ThreadSourceCard(source: source, number: index + 1) { onOpen(source.url) }
                    }
                    if !rest.isEmpty {
                        ThreadMoreSourcesCard(rest: rest, onTap: onShowAll)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, threadPageMargin)
                .padding(.vertical, 1)
            }
        }
        .padding(.top, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sources-row")
    }
}

private struct ThreadSourceCard: View {
    let source: Source
    let number: Int
    let onTap: () -> Void

    var body: some View {
        let title = source.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source.domain : source.title
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.label)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Favicon(url: source.favicon, domain: source.domain, size: 16)
                    Text(source.domain)
                        .font(.caption)
                        .foregroundStyle(Palette.textMuted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(number)")
                        .font(.caption)
                        .foregroundStyle(Palette.textSubtle)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 164, alignment: .topLeading)
            .frame(minHeight: 88, maxHeight: .infinity, alignment: .topLeading)
            .card(radius: 16)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Source \(number): \(title), \(source.domain)")
        .accessibilityAddTraits(.isButton)
    }
}

private struct ThreadMoreSourcesCard: View {
    let rest: [Source]
    let onTap: () -> Void

    var body: some View {
        var seen = Set<String>()
        let stack = rest.filter { seen.insert($0.domain).inserted }.prefix(4)
        return Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .leading) {
                    ForEach(Array(stack.enumerated()), id: \.offset) { index, source in
                        Favicon(url: source.favicon, domain: source.domain, size: 20)
                            .overlay(Circle().stroke(Palette.surfaceRaised, lineWidth: 2))
                            .offset(x: CGFloat(index) * 14)
                    }
                }
                .frame(height: 20)
                Spacer(minLength: 0)
                Text("+\(rest.count) more")
                    .font(.label)
                    .foregroundStyle(Palette.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 164, alignment: .topLeading)
            .frame(minHeight: 88, maxHeight: .infinity, alignment: .topLeading)
            .card(radius: 16)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Show \(rest.count) more sources")
        .accessibilityAddTraits(.isButton)
    }
}

/// Thumbnails from sources that carry an image; tapping one opens its source. Images that fail to load are left out.
private struct ThreadImageStrip: View {
    let sources: [Source]
    let onOpen: (String) -> Void

    @State private var broken: Set<String> = []

    var body: some View {
        let shown = sources.filter { source in
            guard let image = source.image else { return false }
            return WebLink.url(image) != nil && !broken.contains(image)
        }
        if !shown.isEmpty { strip(shown) }
    }

    private func strip(_ shown: [Source]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(shown.enumerated()), id: \.element.url) { _, source in
                    Button {
                        onOpen(source.url)
                    } label: {
                        ZStack {
                            Palette.surfaceSunken
                            if let image = source.image.flatMap(WebLink.url) {
                                AsyncImage(url: image) { phase in
                                    if let loaded = phase.image {
                                        loaded.resizable().scaledToFill()
                                    } else if let error = phase.error, (error as? URLError)?.code != .cancelled {
                                        // A load cancelled by scrolling away is tried again.
                                        Color.clear.onAppear { if let link = source.image { broken.insert(link) } }
                                    }
                                }
                            }
                        }
                        .frame(width: 148, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(source.title.isEmpty ? source.domain : source.title)
                    .accessibilityAddTraits(.isImage)
                }
            }
            .padding(.horizontal, threadPageMargin)
        }
        .padding(.top, 16)
    }
}

// MARK: - Answer

private struct ThreadAnswerHeader: View {
    var body: some View {
        ThreadSectionHeader("Answer") { AppMark(size: 18) }
            .padding(.top, 20)
            .padding(.bottom, 6)
    }
}

/// Placeholder lines where the answer will appear.
struct ThreadAnswerSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ThreadAnswerHeader()
            GeometryReader { geometry in
                VStack(alignment: .leading, spacing: 12) {
                    ForEach([1.0, 0.94, 0.86, 0.58], id: \.self) { fraction in
                        Skeleton().frame(width: geometry.size.width * fraction, height: 14)
                    }
                }
            }
            .frame(height: 14 * 4 + 12 * 3)
        }
        .padding(.horizontal, threadPageMargin)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading answer")
    }
}

struct ThreadAnswerSection: View {
    let turn: Turn
    let onOpenLink: (String) -> Void

    /// Keeps the parsed blocks between renders: while the answer streams, each update parses only
    /// what follows its last finished paragraph.
    @State private var parsed = AnswerBlocksCache()

    var body: some View {
        let blocks = parsed.blocks(turn.answer, sourceCount: turn.sources.count, streaming: turn.status == .streaming)
        VStack(alignment: .leading, spacing: 0) {
            ThreadAnswerHeader()
            AnswerMarkdownView(blocks: blocks)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("answer-text")
        }
        .padding(.horizontal, threadPageMargin)
        .environment(\.openURL, OpenURLAction { url in
            let link = url.absoluteString
            if let number = Citations.numberOf(link) {
                if turn.sources.indices.contains(number - 1) { onOpenLink(turn.sources[number - 1].url) }
            } else {
                onOpenLink(link)
            }
            return .handled
        })
    }
}

// MARK: - After the answer

/// Under a failed answer: asks another signed-in provider the same question, picked from a menu when there are several.
private struct ThreadTryAnotherProvider: View {
    let providers: [Provider]
    let settings: AppSettings
    let onPick: (Provider) -> Void

    var body: some View {
        Group {
            if providers.count == 1, let only = providers.first {
                Button { onPick(only) } label: { label("Try \(only.label)") }
            } else {
                Menu {
                    ThreadProviderChoices(title: "Answer with", providers: providers, settings: settings, onPick: onPick)
                } label: {
                    label("Try another provider")
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("try-another-provider")
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.label)
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// Menu items that pick who answers one question; the active provider stays as it is. Says whose answers are not kept.
private struct ThreadProviderChoices: View {
    let title: String
    let providers: [Provider]
    let settings: AppSettings
    let onPick: (Provider) -> Void

    var body: some View {
        Section(title) {
            ForEach(providers) { provider in
                Button { onPick(provider) } label: {
                    Text(provider.label)
                    if !settings.savesHistory(provider) { Text("Not saved") }
                }
                .accessibilityIdentifier("answer-with-\(provider.rawValue)")
            }
        }
    }
}

/// Share / rewrite / copy, and who answered with which mode; the attribution moves under the
/// buttons when one row is too narrow.
private struct ThreadTurnFooter: View {
    let turn: Turn
    let settings: AppSettings
    let showRewrite: Bool
    let canRewrite: Bool
    /// The providers Rewrite offers in a menu; empty when it asks the active one at once.
    let rewriteWith: [Provider]
    let onRewrite: (Provider?) -> Void
    let onCopy: () -> Void

    /// The answer is kept (its provider has Save history on).
    private var saved: Bool { settings.savesHistory(turn.provider) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                buttons
                Spacer(minLength: 12)
                attribution(wraps: false)
            }
            VStack(alignment: .leading, spacing: 0) {
                buttons
                attribution(wraps: true).padding(.leading, 12)
            }
        }
        .padding(.leading, threadPageMargin - 12)
        .padding(.trailing, threadPageMargin)
        .padding(.top, 10)
    }

    private var buttons: some View {
        HStack(spacing: 0) {
            ShareLink(item: ThreadExport.shareableText(turn), subject: Text(turn.query)) {
                // ShareLink may not take the custom button style: colour it like its neighbours.
                footerIcon("square.and.arrow.up").foregroundStyle(Palette.textMuted)
            }
            .accessibilityLabel("Share answer")
            .accessibilityIdentifier("answer-share")
            if showRewrite {
                Group {
                    if rewriteWith.isEmpty {
                        Button { onRewrite(nil) } label: { footerIcon("arrow.triangle.2.circlepath") }
                    } else {
                        Menu {
                            ThreadProviderChoices(title: "Rewrite with", providers: rewriteWith, settings: settings) { onRewrite($0) }
                        } label: {
                            footerIcon("arrow.triangle.2.circlepath")
                                .foregroundStyle(canRewrite ? Palette.textMuted : Palette.textSubtle.opacity(0.5))
                        }
                    }
                }
                .disabled(!canRewrite)
                .accessibilityLabel("Rewrite answer")
                .accessibilityIdentifier("answer-rewrite")
            }
            Button(action: onCopy) {
                footerIcon("doc.on.doc")
            }
            .accessibilityLabel("Copy answer")
            .accessibilityIdentifier("answer-copy")
        }
        .buttonStyle(ThreadQuietButtonStyle())
    }

    /// One line beside the buttons; under them it wraps, so a large text size never makes the
    /// footer (and with it the whole page) wider than the screen.
    private func attribution(wraps: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: turn.mode.symbolName)
                .font(.system(size: 13))
            Text(ThreadNotes.answeredLabel(mode: turn.mode, provider: turn.provider, saved: saved))
                .font(.caption)
                .lineLimit(wraps ? nil : 1)
        }
        .foregroundStyle(Palette.textSubtle)
        .fixedSize(horizontal: !wraps, vertical: true)
        .frame(minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ThreadNotes.answeredDescription(mode: turn.mode, provider: turn.provider, saved: saved))
        .accessibilityIdentifier("answer-attribution")
    }

    private func footerIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .regular))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

/// Muted icon buttons that dim when disabled.
struct ThreadQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Palette.textMuted : Palette.textSubtle.opacity(0.5))
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

/// Shown under a turn the user stopped; the partial answer stays above it.
private struct ThreadStoppedNote: View {
    let canRetry: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "stop.circle")
                .font(.system(size: 16))
                .foregroundStyle(Palette.textSubtle)
            Text("Stopped")
                .font(.bodyM)
                .foregroundStyle(Palette.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRetry) {
                Text("Retry")
                    .font(.label)
                    .foregroundStyle(canRetry ? Palette.accent : Palette.textSubtle)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canRetry)
            .accessibilityIdentifier("answer-retry")
        }
        .padding(.leading, threadPageMargin)
        .padding(.trailing, threadPageMargin - 12)
        .padding(.top, 12)
    }
}

/// Suggested follow-ups: full-width rows between hairlines, each asking in this thread.
private struct ThreadRelatedSection: View {
    let questions: [String]
    let enabled: Bool
    let onAsk: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ThreadSectionHeader("Related") { sectionSymbol("square.stack.3d.up") }
                .padding(.horizontal, threadPageMargin)
                .padding(.bottom, 6)
            ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                Rectangle().fill(Palette.border).frame(height: 0.5).padding(.horizontal, threadPageMargin)
                Button {
                    onAsk(question)
                } label: {
                    HStack(spacing: 16) {
                        Text(question)
                            .font(.bodyL)
                            .foregroundStyle(enabled ? Palette.textPrimary : Palette.textSubtle)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(enabled ? Palette.accent : Palette.textSubtle)
                    }
                    .padding(.horizontal, threadPageMargin)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .accessibilityHint("Asks this in the thread")
                .accessibilityIdentifier("related-\(index)")
            }
        }
        .padding(.top, 28)
    }
}
