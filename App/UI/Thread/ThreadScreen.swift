import SearchCore
import SwiftUI
import UIKit

/// The answer page for one thread (Android ui/thread/ThreadScreen.kt + ThreadPage.kt +
/// ThreadViewModel.kt): the turns, a follow-up ask bar, and the overflow menu (share, export,
/// delete).
///
/// Scrolling: a new turn scrolls its question to the top; while it streams the page follows the
/// newest text unless the user has scrolled back, in which case a "jump to latest" button appears.
struct ThreadScreen: View {
    let threadId: String

    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var library: ThreadListModel

    @State private var sourcesFor: ThreadSourcesSelection?
    @State private var exportShown = false
    @State private var pendingExport: ThreadExportFormat?
    /// A chosen export is being written (a long thread's PDF takes a moment).
    @State private var exporting = false
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var toast: ThreadToast?
    @State private var failedAsk: ThreadFailedAsk?

    // Scrolling. The latest scroll positions live in a box, not view state, so scrolling alone
    // never re-renders the page; only the derived flags below do, when they flip.
    @State private var scroll = ThreadScrollBox()
    @State private var showTitle = false
    @State private var endHidden = false
    @State private var lastTurnHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var follow = true
    @State private var shownLastTurnId: String?

    private static let scrollSpace = "thread-scroll"
    private static let endID = "thread-end"
    private static let bottomPadding: CGFloat = 24

    var body: some View {
        Group {
            if let thread = library.thread(threadId) {
                page(thread)
            } else if deleting {
                Palette.background
            } else {
                notFound
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Palette.background, for: .navigationBar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-view")
    }

    // MARK: - Page

    private func page(_ thread: SearchThread) -> some View {
        let busy = thread.turns.contains { $0.status == .streaming }
        let lastTurn = thread.turns.last
        let exported = ThreadExport.exportedThread(thread, settings: app.settings)
        let sheetSources = sourcesFor.flatMap { selection in thread.turns.first { $0.id == selection.id }?.sources } ?? []
        return VStack(spacing: 0) {
            GeometryReader { outer in
                ScrollViewReader { proxy in
                    turnList(thread, busy: busy)
                        .onAppear {
                            viewportHeight = outer.size.height
                            guard shownLastTurnId == nil, let last = lastTurn else { return }
                            shownLastTurnId = last.id
                            // Reopening a thread shows its latest question at the top.
                            if thread.turns.count > 1 {
                                DispatchQueue.main.async { proxy.scrollTo(last.id, anchor: .top) }
                            }
                        }
                        .onChange(of: outer.size.height) { height in viewportHeight = height }
                        .onChange(of: lastTurn?.id) { newId in
                            guard let newId, newId != shownLastTurnId else { return }
                            shownLastTurnId = newId
                            follow = true
                            DispatchQueue.main.async {
                                withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(newId, anchor: .top) }
                            }
                        }
                        // Read through a background view's onChange, which runs on the main actor.
                        .backgroundPreferenceValue(ThreadScrollMetricsKey.self) { next in
                            Color.clear
                                .onAppear { scroll.metrics = next }
                                .onChange(of: next) { value in
                                    let previous = scroll.metrics
                                    scroll.metrics = value
                                    let title = (value.top ?? 0) < -40
                                    if title != showTitle { showTitle = title }
                                    let hidden = (value.end ?? 0) > viewportHeight + 40
                                    if hidden != endHidden { endHidden = hidden }
                                    if let height = value.lastTurnHeight, abs(height - lastTurnHeight) > 0.5 { lastTurnHeight = height }
                                    scrollFollowing(previous: previous, next: value, busy: busy, proxy: proxy)
                                }
                        }
                        .overlay(alignment: .bottom) {
                            bottomEdge(busy: busy, proxy: proxy)
                        }
                }
            }
            .threadToast($toast)
            askArea(thread, lastTurn: lastTurn, busy: busy)
        }
        .navigationTitle(showTitle ? thread.title : "")
        .toolbar {
            // The title in the app typeface (the system title font would be the only non-mono text).
            ToolbarItem(placement: .principal) {
                Text(thread.title)
                    .font(ShellFont.titleMedium)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .opacity(showTitle ? 1 : 0)
                    .animation(.easeInOut(duration: 0.15), value: showTitle)
                    .accessibilityHidden(!showTitle)
                    .accessibilityAddTraits(.isHeader)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                overflowMenu(thread, exported: exported, busy: busy)
            }
        }
        .sheet(item: $sourcesFor) { _ in
            SourcesSheet(sources: sheetSources, onOpen: openLink)
        }
        // A retry clears the turn's sources: close the sheet rather than show an empty list.
        .onChange(of: sheetSources.isEmpty) { empty in
            if empty { sourcesFor = nil }
        }
        .sheet(isPresented: $exportShown, onDismiss: { runPendingExport(thread) }) {
            ThreadExportSheet(leftOut: ThreadExport.leftOutNote(thread, settings: app.settings)) { format in
                pendingExport = format
                exportShown = false
            }
        }
        .alert("Delete thread?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the thread and its answers from your library.")
        }
    }

    private func turnList(_ thread: SearchThread, busy: Bool) -> some View {
        let actions = ThreadTurnActions(
            showSources: { turn in sourcesFor = ThreadSourcesSelection(id: turn.id) },
            openLink: openLink,
            retry: { turn, provider in retry(turn, with: provider) },
            copy: { turn in copy(turn) },
            askRelated: { question in
                let last = thread.turns.last
                followUp(question, mode: last?.mode ?? app.settings.defaultMode, focus: last?.focus ?? .web)
            }
        )
        // Room under the latest turn so its question can reach the top while its answer is short.
        let filler = thread.turns.count > 1 ? max(0, viewportHeight - lastTurnHeight - Self.bottomPadding) : 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(thread.turns.enumerated()), id: \.element.id) { index, turn in
                    let isLast = index == thread.turns.count - 1
                    ThreadTurnView(
                        turn: turn,
                        index: index,
                        isLast: isLast,
                        busy: busy,
                        settings: app.settings,
                        signedIn: app.authState.sessions.map(\.provider),
                        actions: actions
                    )
                    // Only the turn that changed re-renders (and re-parses its Markdown).
                    .equatable()
                    .id(turn.id)
                    .background {
                        if isLast {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: ThreadScrollMetricsKey.self,
                                    value: ThreadScrollMetrics(lastTurnHeight: geometry.size.height)
                                )
                            }
                        }
                    }
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.endID)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: ThreadScrollMetricsKey.self,
                                value: ThreadScrollMetrics(end: geometry.frame(in: .named(Self.scrollSpace)).minY)
                            )
                        }
                    }
                Color.clear.frame(height: filler)
            }
            .readableWidth()
            .padding(.bottom, Self.bottomPadding)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ThreadScrollMetricsKey.self,
                        value: ThreadScrollMetrics(top: geometry.frame(in: .named(Self.scrollSpace)).minY)
                    )
                }
            }
        }
        .coordinateSpace(name: Self.scrollSpace)
        .scrollDismissesKeyboard(.interactively)
    }

    /// Keeps the newest text in view while a turn streams. Content moving down (the user scrolling
    /// back) stops following; reaching the end again resumes it.
    private func scrollFollowing(previous: ThreadScrollMetrics, next: ThreadScrollMetrics, busy: Bool, proxy: ScrollViewProxy) {
        guard let end = next.end, viewportHeight > 0 else { return }
        if end <= viewportHeight + 1 {
            if !follow { follow = true }
            return
        }
        if let before = previous.top, let now = next.top, now > before + 0.5 {
            if follow { follow = false }
            return
        }
        if follow && busy {
            proxy.scrollTo(Self.endID, anchor: .bottom)
        }
    }

    /// The fade the content runs under, and "jump to latest" when the end is out of view.
    private func bottomEdge(busy: Bool, proxy: ScrollViewProxy) -> some View {
        let endHidden = self.endHidden
        let showJump = endHidden && !(follow && busy)
        return ZStack(alignment: .bottom) {
            LinearGradient(colors: [Palette.background.opacity(0), Palette.background], startPoint: .top, endPoint: .bottom)
                .frame(height: 16)
                .allowsHitTesting(false)
            if showJump {
                Button {
                    follow = true
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(Self.endID, anchor: .bottom) }
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Palette.textPrimary)
                        .frame(width: 36, height: 36)
                        .background(Palette.surfaceRaised, in: Circle())
                        .overlay(Circle().stroke(Palette.border, lineWidth: 1))
                        .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
                .accessibilityLabel("Jump to latest")
                .accessibilityIdentifier("jump-to-latest")
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: showJump)
    }

    // MARK: - Ask bar

    private func askArea(_ thread: SearchThread, lastTurn: Turn?, busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = ThreadNotes.followUpNotice(thread, active: app.activeProvider) {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, threadPageMargin)
                    .accessibilityIdentifier("follow-up-notice")
            }
            if let failedAsk {
                ErrorNotice(message: failedAsk.message, actionLabel: busy ? nil : "Retry") {
                    followUp(failedAsk.query, mode: failedAsk.mode, focus: failedAsk.focus)
                }
                .padding(.horizontal, 12)
            }
            AskBar(
                placeholder: "Ask a follow-up",
                defaultMode: lastTurn?.mode ?? app.settings.defaultMode,
                defaultFocus: lastTurn?.focus ?? .web,
                isStreaming: busy,
                onSubmit: { query, mode, focus in followUp(query, mode: mode, focus: focus) },
                onStop: { app.container.engine.stop(threadId: threadId) }
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .readableWidth()
        .padding(.top, 4)
        .background(Palette.background)
        .animation(.easeInOut(duration: 0.2), value: failedAsk)
    }

    // MARK: - Menu

    private func overflowMenu(_ thread: SearchThread, exported: SearchThread?, busy: Bool) -> some View {
        let shareNote = ThreadExport.shareDisabledReason(thread, settings: app.settings)
        let exportNote = ThreadExport.disabledReason(thread, settings: app.settings)
        return Menu {
            Button {
                shareThread(thread)
            } label: {
                Label {
                    Text("Share thread")
                    if let shareNote { Text(shareNote) }
                } icon: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
            .disabled(exported == nil)
            .accessibilityIdentifier("share-thread")
            Button {
                exportShown = true
            } label: {
                Label {
                    Text("Export")
                    if let exportNote { Text(exportNote) }
                } icon: {
                    Image(systemName: "arrow.down.doc")
                }
            }
            .disabled(busy || exporting || exported == nil)
            .accessibilityIdentifier("export-thread")
            Divider()
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label("Delete thread", systemImage: "trash")
            }
            .accessibilityIdentifier("delete-thread")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Palette.textPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More options")
        .accessibilityIdentifier("thread-menu")
    }

    // MARK: - Actions

    private func openLink(_ link: String) {
        if !ThreadLinks.open(link) {
            toast = ThreadToast(message: WebLink.isWeb(link) ? "No app on this device can open this link." : "The app only opens web links.")
        }
    }

    private func copy(_ turn: Turn) {
        UIPasteboard.general.string = ThreadExport.copyableText(turn)
        toast = ThreadToast(message: "Copied to clipboard")
    }

    /// Asks the turn's question again: `provider` when one was picked, else the active one.
    private func retry(_ turn: Turn, with provider: Provider?) {
        guard !app.container.engine.isRunning(threadId: threadId) else { return }
        let engine = app.container.engine
        let id = threadId
        Task { await engine.retry(threadId: id, turnId: turn.id, provider: provider) }
    }

    /// Asks in this thread; when it cannot start, the question stays on screen with Retry.
    private func followUp(_ query: String, mode: SearchMode, focus: Focus) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !app.container.engine.isRunning(threadId: threadId) else { return }
        failedAsk = nil
        Task {
            if let message = await app.followUp(threadId, query, mode: mode, focus: focus) {
                failedAsk = ThreadFailedAsk(message: message, query: query, mode: mode, focus: focus)
            }
        }
    }

    private func shareThread(_ thread: SearchThread) {
        guard let text = ThreadExport.shareableText(thread, settings: app.settings),
              let exported = ThreadExport.exportedThread(thread, settings: app.settings) else { return }
        ThreadLinks.share(text: text, subject: exported.title)
    }

    /// Writes the chosen export off the main thread (a long thread's PDF takes a while), then opens
    /// the share sheet. An export that is not ready at once says so meanwhile.
    private func runPendingExport(_ thread: SearchThread) {
        guard let format = pendingExport, !exporting else { return }
        pendingExport = nil
        exporting = true
        let settings = app.settings
        Task {
            let preparing = ThreadToast(message: "Preparing export…")
            let notice = Task {
                try await Task.sleep(nanoseconds: 300_000_000)
                toast = preparing
            }
            let written = await Task.detached(priority: .userInitiated) {
                Result { try ThreadExportFile.write(thread, settings: settings, format: format) }
            }.value
            notice.cancel()
            exporting = false
            if toast == preparing { toast = nil }
            switch written {
            case let .success(url):
                ThreadLinks.share([url]) { completed in
                    // The copy handed to the chosen app is no longer needed.
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    if completed { toast = ThreadToast(message: "Exported") }
                }
            case .failure:
                toast = ThreadToast(message: "Couldn't export this thread. Please try again.")
            }
        }
    }

    private func delete() {
        deleting = true
        let container = app.container
        let id = threadId
        container.engine.stop(threadId: id)
        if app.path.last == .thread(id) { app.path.removeLast() }
        // Removed once the page has animated away, so it never flashes "Thread not found".
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            await container.threads.delete(id)
        }
    }

    // MARK: - Not found

    private var notFound: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 36))
                .foregroundStyle(Palette.textSubtle)
                .accessibilityHidden(true)
            Text("Thread not found")
                .font(.titleL)
                .foregroundStyle(Palette.textPrimary)
                .padding(.top, 16)
            Text("It may have been deleted, or its answers were not saved.")
                .font(.bodyM)
                .foregroundStyle(Palette.textMuted)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            Button {
                if !app.path.isEmpty { app.path.removeLast() }
            } label: {
                Text("Go back")
                    .font(.label)
                    .foregroundStyle(Palette.textPrimary)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 44)
                    .overlay(Capsule().stroke(Palette.borderStrong, lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 24)
            Spacer()
            // Optical centring: sit slightly above the middle.
            Spacer().frame(height: 56)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity)
    }
}

/// Which turn's sources the sheet shows.
private struct ThreadSourcesSelection: Identifiable {
    let id: String
}

/// A follow-up that could not start, kept for Retry.
private struct ThreadFailedAsk: Equatable {
    let message: String
    let query: String
    let mode: SearchMode
    let focus: Focus
}

/// Holds the previous metrics between preference updates without being view state.
private final class ThreadScrollBox {
    var metrics = ThreadScrollMetrics()
}

/// Positions inside the thread's scroll view (its own coordinate space): the content's top, the
/// end of the turns, and the height of the latest turn. Each reporter fills its own field.
private struct ThreadScrollMetrics: Equatable {
    var top: CGFloat?
    var end: CGFloat?
    var lastTurnHeight: CGFloat?
}

private struct ThreadScrollMetricsKey: PreferenceKey {
    static let defaultValue = ThreadScrollMetrics()

    static func reduce(value: inout ThreadScrollMetrics, nextValue: () -> ThreadScrollMetrics) {
        let next = nextValue()
        if let top = next.top { value.top = top }
        if let end = next.end { value.end = end }
        if let height = next.lastTurnHeight { value.lastTurnHeight = height }
    }
}
