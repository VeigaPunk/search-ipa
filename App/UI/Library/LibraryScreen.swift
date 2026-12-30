import SearchCore
import SwiftUI

/// Library (Android ui/library/LibraryScreen.kt + LibraryViewModel.kt): threads grouped by recency,
/// a filter over titles, questions and answers, and delete with Undo (swipe or the row's menu).
struct LibraryScreen: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var library: ThreadListModel

    @State private var query = ""
    @State private var toast: ThreadToast?
    @FocusState private var searchFocused: Bool

    /// Matches the Android Undo snackbar (SnackbarDuration.Long).
    private static let undoSeconds: Double = 10

    var body: some View {
        VStack(spacing: 0) {
            header
            if !library.threads.isEmpty {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }
            TimelineView(.everyMinute) { context in
                content(now: context.date)
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .threadToast($toast, seconds: Self.undoSeconds)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-view")
    }

    private var header: some View {
        HStack {
            Text("Library")
                .font(.mono(28, .medium, relativeTo: .largeTitle))
                .foregroundStyle(Palette.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            AccountButton(identifier: "library-settings")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .frame(minHeight: 56)
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17))
                .foregroundStyle(Palette.textSubtle)
                .accessibilityHidden(true)
            TextField("Search your threads", text: $query, prompt: Text("Search your threads").foregroundColor(Palette.textSubtle))
                .font(.bodyL)
                .foregroundStyle(Palette.textPrimary)
                .tint(Palette.accent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
                .accessibilityIdentifier("library-search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(Palette.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 48)
        .background(Palette.surfaceSunken, in: Capsule())
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        // Off the Library tab, streaming answers still update `library.threads`; skip the search
        // and sort until Library is the active tab.
        let active = app.tab == .library
        let sections = active ? LibrarySection.build(library.threads, query: query, now: now) : []
        if library.threads.isEmpty {
            LibraryEmptyNotice(
                symbol: "books.vertical",
                title: "Your library is empty",
                message: "Ask your first question on Home. Threads with saved answers stay here so you can pick them up later."
            )
        } else if !active {
            EmptyView()
        } else if sections.isEmpty {
            LibraryEmptyNotice(
                symbol: "magnifyingglass",
                title: "No matches for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”",
                message: "Try another word from a thread's title, question or answer."
            )
        } else {
            List {
                ForEach(sections) { section in
                    Text(section.group.label)
                        .font(.caption)
                        .foregroundStyle(Palette.textSubtle)
                        .padding(.horizontal, 20)
                        .padding(.top, 18)
                        .padding(.bottom, 4)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Palette.background)
                        .listRowSeparator(.hidden)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(section.rows) { row in
                        let thread = row.thread
                        LibraryRow(
                            thread: thread,
                            excerpt: row.excerpt,
                            now: now,
                            saved: LibraryFilter.isSaved(thread, settings: app.settings),
                            onOpen: { app.path.append(.thread(thread.id)) },
                            onShare: shareAction(thread),
                            onDelete: { delete(thread) }
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Palette.background)
                        .listRowSeparator(thread.id == section.rows.last?.id ? .hidden : .visible)
                        .listRowSeparatorTint(Palette.border)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 20 }
                        .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width - 20 }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                delete(thread)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    /// Share text of the kept answers; nil (no Share item) when none is kept.
    private func shareAction(_ thread: SearchThread) -> (() -> Void)? {
        guard let text = ThreadExport.shareableText(thread, settings: app.settings),
              let exported = ThreadExport.exportedThread(thread, settings: app.settings) else { return nil }
        return { ThreadLinks.share(text: text, subject: exported.title) }
    }

    /// Stops a running answer and removes the thread; Undo puts the same thread back.
    private func delete(_ thread: SearchThread) {
        let container = app.container
        if container.engine.isRunning(threadId: thread.id) { container.engine.stop(threadId: thread.id) }
        Task {
            await container.threads.delete(thread.id)
            toast = ThreadToast(message: "Thread deleted", actionLabel: "Undo") {
                let current = container.threads.thread(thread.id)
                guard current == nil else { return }
                var restored = thread
                // A turn stopped by the delete is not streaming any more.
                restored.turns = restored.turns.map { turn in
                    var turn = turn
                    if turn.status == .streaming { turn.status = .stopped }
                    return turn
                }
                Task { await container.threads.restore(restored) }
            }
        }
    }
}

/// Threads of one recency group, newest first.
private struct LibrarySection: Identifiable {
    struct Row: Identifiable {
        let thread: SearchThread
        /// Where the search found its text when only an answer has it.
        let excerpt: String?
        var id: String { thread.id }
    }

    let group: RecencyGroup
    let rows: [Row]

    var id: Int { group.rawValue }

    static func build(_ threads: [SearchThread], query: String, now: Date) -> [LibrarySection] {
        let nowMillis = epochMillis(now)
        let matching: [Row] = threads
            .sorted { $0.updatedAt > $1.updatedAt }
            .compactMap { thread in
                switch LibraryFilter.match(thread, query: query) {
                case nil: return nil
                case .row: return Row(thread: thread, excerpt: nil)
                case let .answer(excerpt): return Row(thread: thread, excerpt: excerpt)
                }
            }
        let grouped = Dictionary(grouping: matching) { RecencyGroup(epochMillis: $0.thread.updatedAt, nowMillis: nowMillis) }
        return grouped.keys.sorted().map { LibrarySection(group: $0, rows: grouped[$0] ?? []) }
    }
}

private struct LibraryRow: View {
    let thread: SearchThread
    /// Shown instead of the usual preview when a search found its text in an answer.
    let excerpt: String?
    let now: Date
    let saved: Bool
    let onOpen: () -> Void
    let onShare: (() -> Void)?
    let onDelete: () -> Void

    var body: some View {
        let preview = excerpt ?? LibraryFilter.preview(thread)
        let sourceCount = LibraryFilter.sourceCount(thread)
        let provider = thread.turns.last { !$0.answer.isEmpty }?.provider ?? thread.turns.last?.provider
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                Text(LibraryFilter.title(thread))
                    .font(.titleM)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(2)
                if !preview.isEmpty {
                    Text(preview)
                        .font(.bodyM)
                        .foregroundStyle(Palette.textMuted)
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                metadata(sourceCount: sourceCount, provider: provider)
                    .font(.caption)
                    .foregroundStyle(Palette.textSubtle)
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Delete", onDelete)
        .accessibilityIdentifier("library-row-\(thread.id)")
        .contextMenu {
            Button(action: onOpen) {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            if let onShare {
                Button(action: onShare) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// Time, source count and provider form one text that wraps together; the streaming status and
    /// the "Not saved" badge keep their own size instead of squeezing it into ellipses.
    private func metadata(sourceCount: Int, provider: Provider?) -> some View {
        var details = Text(relativeTime(thread.updatedAt, now: now))
        if sourceCount > 0 {
            let countLabel = sourceCount == 1 ? "1 source" : "\(sourceCount) sources"
            details = details + Text("  ·  ") + Text(Image(systemName: "link")) + Text(" ") + Text(countLabel)
        }
        if let provider {
            details = details + Text("  ·  ") + Text(provider.label)
        }
        let streaming = HStack(spacing: 6) {
            LibraryStreamingDot()
            Text("Answering")
                .foregroundStyle(Palette.accent)
        }
        let badge = Text("Not saved")
            .foregroundStyle(Palette.textMuted)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .overlay(Capsule().stroke(Palette.border, lineWidth: 1))
            .accessibilityIdentifier("not-saved")

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                if LibraryFilter.isStreaming(thread) { streaming }
                details.lineLimit(1)
                if !saved { badge }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    if LibraryFilter.isStreaming(thread) { streaming }
                    details
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
                if !saved { badge }
            }
            VStack(alignment: .leading, spacing: 6) {
                if LibraryFilter.isStreaming(thread) { streaming }
                details.fixedSize(horizontal: false, vertical: true)
                if !saved { badge }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A pulsing accent dot beside "Answering".
private struct LibraryStreamingDot: View {
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(Palette.accent)
            .frame(width: 7, height: 7)
            .opacity(dim ? 0.3 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityHidden(true)
    }
}

private struct LibraryEmptyNotice: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(Palette.textSubtle)
                .accessibilityHidden(true)
            Text(title)
                .font(.titleM)
                .foregroundStyle(Palette.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 14)
            Text(message)
                .font(.bodyM)
                .foregroundStyle(Palette.textMuted)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            Spacer()
            Spacer().frame(height: 48)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("library-empty")
    }
}
