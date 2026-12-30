import SearchCore
import SwiftUI

/// Discover (Android ui/discover/DiscoverScreen.kt + DiscoverViewModel.kt): recent stories per
/// topic from the active provider. Tapping a story asks about it with News focus; the small open
/// button shows the publisher's page.
struct DiscoverScreen: View {
    @EnvironmentObject private var app: AppModel
    @StateObject private var model = DiscoverModel()

    var body: some View {
        VStack(spacing: 0) {
            header
            DiscoverTopicChips(selected: model.topic) { topic in model.select(topic, backend: app.container.backend) }
            if let message = model.actionError {
                ErrorNotice(message: message, actionLabel: "Dismiss") { model.actionError = nil }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .transition(.opacity)
            }
            TimelineView(.everyMinute) { context in
                feed(now: context.date)
            }
        }
        .background(Palette.background.ignoresSafeArea())
        .animation(.easeInOut(duration: 0.2), value: model.actionError)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("discover-view")
        .task {
            // The first visit loads the current topic; coming back to the tab keeps what is loaded.
            model.appeared(backend: app.container.backend)
        }
        .onChange(of: app.activeProvider) { _ in
            // Another provider's stories replace this one's.
            model.providerChanged(backend: app.container.backend)
        }
    }

    private var header: some View {
        HStack {
            Text("Discover")
                .font(.mono(28, .medium, relativeTo: .largeTitle))
                .foregroundStyle(Palette.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            AccountButton(identifier: "discover-settings")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 56)
    }

    @ViewBuilder
    private func feed(now: Date) -> some View {
        let feed = model.feed
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let items = feed.items {
                    if let error = feed.error {
                        ErrorNotice(message: error, actionLabel: "Retry") { reload() }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    if items.isEmpty {
                        DiscoverEmptyFeed(topic: model.topic, onRefresh: reload)
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let time = publishedLabel(item.publishedDate, now: now)
                        let opening = model.openingURL == item.url
                        if index == 0 {
                            DiscoverHeroStory(item: item, time: time, opening: opening,
                                              onOpen: { open(item) }, onOpenArticle: { openArticle(item) })
                        } else {
                            if index > 1 {
                                Rectangle().fill(Palette.border).frame(height: 0.5).padding(.horizontal, 16)
                            }
                            DiscoverCompactStory(item: item, time: time, opening: opening,
                                                 onOpen: { open(item) }, onOpenArticle: { openArticle(item) })
                        }
                    }
                } else if let error = feed.error {
                    ErrorNotice(message: error, actionLabel: "Retry") { reload() }
                        .padding(16)
                } else {
                    DiscoverSkeletonFeed()
                }
            }
            .readableWidth()
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .id(model.topic)
        .refreshable {
            await model.refresh(backend: app.container.backend)
        }
    }

    private func reload() {
        let backend = app.container.backend
        Task { await model.refresh(backend: backend) }
    }

    private func open(_ item: DiscoverItem) {
        guard model.openingURL == nil else { return }
        model.openingURL = item.url
        model.actionError = nil
        Task {
            let error = await app.askNew(DiscoverText.storyQuestion(item), mode: app.settings.defaultMode, focus: .news)
            model.openingURL = nil
            if let error { model.actionError = error }
        }
    }

    private func openArticle(_ item: DiscoverItem) {
        if !ThreadLinks.open(item.url) {
            model.actionError = "No app on this device can open web links."
        }
    }
}

/// Stories per topic, cached for the life of the screen so switching chips is instant; pull to
/// refresh is the only way to reload a topic that already has stories, apart from a change of active
/// provider, which drops every cached topic.
@MainActor
final class DiscoverModel: ObservableObject {
    /// One topic's feed. `items` is nil until the first successful load.
    struct Feed {
        var items: [DiscoverItem]?
        var loading = false
        /// Last load failed: shown in place of the feed without items, above them otherwise.
        var error: String?
    }

    @Published private(set) var topic: DiscoverTopic = .top
    @Published private(set) var feeds: [DiscoverTopic: Feed] = [:]
    /// Url of the story whose thread is being started.
    @Published var openingURL: String?
    /// Opening a story failed (or the article could not be shown).
    @Published var actionError: String?

    private var loads: [DiscoverTopic: Task<Void, Never>] = [:]

    private static let genericLoadError = "Couldn't load stories. Please try again."

    var feed: Feed { feeds[topic] ?? Feed(loading: true) }

    func select(_ topic: DiscoverTopic, backend: SearchBackend) {
        self.topic = topic
        load(topic, force: false, backend: backend)
    }

    /// Loads the current topic unless it already has a feed (loaded, loading or failed).
    func appeared(backend: SearchBackend) {
        if feeds[topic] == nil { load(topic, force: false, backend: backend) }
    }

    /// Drops every topic's stories (they came from the provider that was active) and loads the current one.
    func providerChanged(backend: SearchBackend) {
        loads.values.forEach { $0.cancel() }
        loads.removeAll()
        feeds.removeAll()
        load(topic, force: false, backend: backend)
    }

    /// Reloads the current topic even when it is cached; returns when the load finishes.
    func refresh(backend: SearchBackend) async {
        load(topic, force: true, backend: backend)
        await loads[topic]?.value
    }

    private func load(_ topic: DiscoverTopic, force: Bool, backend: SearchBackend) {
        if let running = loads[topic], !running.isCancelled, feeds[topic]?.loading == true { return }
        if !force, feeds[topic]?.items != nil { return }
        var feed = feeds[topic] ?? Feed()
        feed.loading = true
        feed.error = nil
        feeds[topic] = feed
        loads[topic] = Task { [weak self] in
            do {
                let items = try await backend.discover(topic)
                var seen = Set<String>()
                let unique = items.filter { seen.insert($0.url).inserted }
                guard !Task.isCancelled else { return }
                self?.feeds[topic] = Feed(items: unique)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let message = (error as? SearchError)?.message ?? Self.genericLoadError
                var failed = self?.feeds[topic] ?? Feed()
                failed.loading = false
                failed.error = message
                self?.feeds[topic] = failed
            }
        }
    }
}

// MARK: - Pieces

private struct DiscoverTopicChips: View {
    let selected: DiscoverTopic
    let onSelect: (DiscoverTopic) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DiscoverTopic.allCases) { topic in
                    let isSelected = topic == selected
                    Button {
                        onSelect(topic)
                    } label: {
                        Text(topic.label)
                            .font(.label)
                            .foregroundStyle(isSelected ? Palette.accent : Palette.textMuted)
                            .lineLimit(1)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 36)
                            .background(isSelected ? Palette.accentSoft : Palette.background, in: Capsule())
                            .overlay(Capsule().stroke(isSelected ? Palette.accentSoft : Palette.border, lineWidth: 1))
                            .padding(.vertical, 6)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .accessibilityIdentifier("topic-\(topic.rawValue)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }
}

private struct DiscoverHeroStory: View {
    let item: DiscoverItem
    let time: String?
    let opening: Bool
    let onOpen: () -> Void
    let onOpenArticle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    if item.image != nil {
                        DiscoverStoryImage(item: item, fallbackSize: 40)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .padding(.bottom, 14)
                    }
                    Text(item.title)
                        .font(.mono(22, .medium, relativeTo: .title2))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if let summary = item.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(summary)
                            .font(.bodyM)
                            .foregroundStyle(Palette.textMuted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(opening)
            .accessibilityHint("Asks about this story")
            DiscoverStoryMeta(item: item, time: time, opening: opening, onOpenArticle: onOpenArticle)
                .padding(.top, 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct DiscoverCompactStory: View {
    let item: DiscoverItem
    let time: String?
    let opening: Bool
    let onOpen: () -> Void
    let onOpenArticle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 14) {
                        Text(item.title)
                            .font(.titleM)
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if item.image != nil {
                            DiscoverStoryImage(item: item, fallbackSize: 22)
                                .frame(width: 76, height: 76)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    if let summary = item.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(summary)
                            .font(.bodyM)
                            .foregroundStyle(Palette.textMuted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(opening)
            .accessibilityHint("Asks about this story")
            DiscoverStoryMeta(item: item, time: time, opening: opening, onOpenArticle: onOpenArticle)
                .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

/// Story image over a quiet fallback (the site's favicon on a sunken panel) that shows while
/// loading or on failure.
private struct DiscoverStoryImage: View {
    let item: DiscoverItem
    let fallbackSize: CGFloat

    var body: some View {
        ZStack {
            Palette.surfaceSunken
            Favicon(url: item.favicon, domain: item.domain, size: fallbackSize)
            if let url = item.image.flatMap(WebLink.url) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    }
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

private struct DiscoverStoryMeta: View {
    let item: DiscoverItem
    let time: String?
    let opening: Bool
    let onOpenArticle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Favicon(url: item.favicon, domain: item.domain, size: 16)
            HStack(spacing: 0) {
                Text(item.domain)
                    .font(.caption)
                    .foregroundStyle(Palette.textMuted)
                    .lineLimit(1)
                if let time {
                    Text("  ·  \(time)")
                        .font(.caption)
                        .foregroundStyle(Palette.textSubtle)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                if opening {
                    ProgressView().controlSize(.small).tint(Palette.accent)
                } else {
                    Button(action: onOpenArticle) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 17))
                            .foregroundStyle(Palette.textSubtle)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open article on \(item.domain)")
                }
            }
            .frame(width: 48, height: 48)
        }
    }
}

private struct DiscoverSkeletonFeed: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Skeleton(cornerRadius: 16).aspectRatio(16 / 9, contentMode: .fit)
                GeometryReader { geometry in
                    VStack(alignment: .leading, spacing: 0) {
                        Skeleton().frame(width: geometry.size.width * 0.92, height: 22)
                        Skeleton().frame(width: geometry.size.width * 0.6, height: 22).padding(.top, 8)
                        Skeleton().frame(height: 14).padding(.top, 14)
                        Skeleton().frame(width: geometry.size.width * 0.4, height: 12).padding(.top, 8)
                    }
                }
                .frame(height: 22 + 8 + 22 + 14 + 14 + 8 + 12)
                .padding(.top, 16)
            }
            .padding(16)
            ForEach(0..<4, id: \.self) { _ in
                HStack(alignment: .top, spacing: 14) {
                    GeometryReader { geometry in
                        VStack(alignment: .leading, spacing: 0) {
                            Skeleton().frame(height: 16)
                            Skeleton().frame(width: geometry.size.width * 0.7, height: 16).padding(.top, 8)
                            Skeleton().frame(width: geometry.size.width * 0.35, height: 12).padding(.top, 14)
                        }
                    }
                    .frame(height: 16 + 8 + 16 + 14 + 12)
                    Skeleton(cornerRadius: 10).frame(width: 76, height: 76)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading stories")
    }
}

private struct DiscoverEmptyFeed: View {
    let topic: DiscoverTopic
    let onRefresh: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "newspaper")
                .font(.system(size: 26))
                .foregroundStyle(Palette.textSubtle)
                .accessibilityHidden(true)
            Text("No \(topic.label) stories right now")
                .font(.titleM)
                .foregroundStyle(Palette.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.top, 12)
            Button(action: onRefresh) {
                Text("Refresh")
                    .font(.label)
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
        .padding(.vertical, 64)
    }
}
