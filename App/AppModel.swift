import SearchCore
import SwiftUI

/// Pushed over the tab shell (the tab bar is hidden on these screens, as on Android).
enum Route: Hashable {
    case thread(String)
    case settings
    case addProvider(Provider)
    case licences
}

enum Tab: Hashable {
    case home, discover, library
}

/// The UI's single observable entry point: mirrors the core repositories' state on the main actor
/// and holds navigation. Screens read it with `@EnvironmentObject var app: AppModel`. The thread
/// list lives apart, in `library`, so a streaming answer only re-renders the screens that show threads.
@MainActor
final class AppModel: ObservableObject {
    let container: AppContainer
    let library = ThreadListModel()

    @Published private(set) var authState: AuthState = .loading
    @Published private(set) var deviceSignIn: DeviceSignIn?
    @Published private(set) var settings = AppSettings()
    @Published var path: [Route] = []
    @Published var tab: Tab = .home

    private var observers: [Task<Void, Never>] = []
    private var started = false
    /// Settings changes are written one at a time, in the order they were made.
    private let settingsWrites = OrderedTaskQueue()

    init(container: AppContainer) {
        self.container = container
        settings = container.settings.settings.value
    }

    var colorScheme: ColorScheme? {
        switch settings.theme {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var activeProvider: Provider? { authState.activeProvider }

    /// Starts mirroring the repositories and restores stored state; idempotent.
    func start() async {
        guard !started else { return }
        started = true
        let c = container
        let library = self.library
        observers = [
            Task { [weak self] in for await v in c.auth.state.values() { self?.authState = v } },
            Task { [weak self] in for await v in c.auth.deviceSignIn.values() { self?.deviceSignIn = v } },
            Task { [weak self] in for await v in c.settings.settings.values() { self?.settings = v } },
            Task { [weak library] in for await v in c.threads.threads.values() { library?.threads = v } },
        ]
        await c.threads.load()
        await c.auth.load()
    }

    /// Starts a new thread and opens it. Returns the error message to show when it could not start.
    @discardableResult
    func askNew(_ query: String, mode: SearchMode, focus: Focus) async -> String? {
        do {
            let id = try await container.engine.ask(threadId: nil, query: query, mode: mode, focus: focus)
            path.append(.thread(id))
            return nil
        } catch {
            return (error as? SearchError)?.message ?? error.localizedDescription
        }
    }

    /// Asks a follow-up in `threadId`. Returns the error message to show when it could not start.
    @discardableResult
    func followUp(_ threadId: String, _ query: String, mode: SearchMode, focus: Focus) async -> String? {
        do {
            _ = try await container.engine.ask(threadId: threadId, query: query, mode: mode, focus: focus)
            return nil
        } catch {
            return (error as? SearchError)?.message ?? error.localizedDescription
        }
    }

    func updateSettings(_ transform: @escaping @Sendable (AppSettings) -> AppSettings) {
        let settings = container.settings
        settingsWrites.enqueue { await settings.update(transform) }
    }
}

/// Every thread, newest first, mirrored from `ThreadRepository` on the main actor. Published on each
/// change of any thread (a streaming answer changes several times a second), so only the screens
/// that list or show threads observe it.
@MainActor
final class ThreadListModel: ObservableObject {
    @Published fileprivate(set) var threads: [SearchThread] = []

    func thread(_ id: String) -> SearchThread? { threads.first { $0.id == id } }
}
