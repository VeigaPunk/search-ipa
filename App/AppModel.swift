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
/// and holds navigation. Screens read it with `@EnvironmentObject var app: AppModel`.
@MainActor
final class AppModel: ObservableObject {
    let container: AppContainer

    @Published private(set) var authState: AuthState = .loading
    @Published private(set) var deviceSignIn: DeviceSignIn?
    @Published private(set) var settings = AppSettings()
    @Published private(set) var threads: [SearchThread] = []
    @Published var path: [Route] = []
    @Published var tab: Tab = .home

    private var observers: [Task<Void, Never>] = []
    private var started = false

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
        observers = [
            Task { [weak self] in for await v in c.auth.state.values() { self?.authState = v } },
            Task { [weak self] in for await v in c.auth.deviceSignIn.values() { self?.deviceSignIn = v } },
            Task { [weak self] in for await v in c.settings.settings.values() { self?.settings = v } },
            Task { [weak self] in for await v in c.threads.threads.values() { self?.threads = v } },
        ]
        await c.threads.load()
        await c.auth.load()
    }

    func thread(_ id: String) -> SearchThread? { threads.first { $0.id == id } }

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
        Task { await container.settings.update(transform) }
    }
}
