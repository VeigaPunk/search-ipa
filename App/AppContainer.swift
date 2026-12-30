import Foundation
import SearchCore
import UIKit

/// Manual dependency graph: one instance per process.
final class AppContainer {
    let transport: HTTPTransport
    let auth: AuthRepository
    let settings: SettingsRepository
    let threads: ThreadRepository
    let backend: SearchBackend
    let engine: ThreadEngine
    let presenter: SignInPresenter
    /// Debug builds only: the fixture server the provider hosts are rewritten to (UI tests).
    let fixtureBase: URL?

    @MainActor
    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        let directory = AppContainer.dataDirectory()
        let secrets = KeychainStore()
        #if DEBUG
        if arguments.contains("-resetState") {
            try? secrets.delete()
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        fixtureBase = AppContainer.argument("-fixtureBase", in: arguments).flatMap(URL.init(string:))
        #else
        fixtureBase = nil
        #endif

        let network = URLSessionTransport()
        let fixtureRouting = fixtureBase.map { HostRewritingTransport(base: $0, inner: network) }
        if let fixtureRouting {
            transport = fixtureRouting
        } else {
            transport = network
        }
        let now: @Sendable () -> Date = { Date() }
        // OAuth endpoints must be https; a fixture run also accepts the fixture server's own origin.
        let fixtureOrigin = fixtureBase
        let auth = AuthRepositoryImpl(transport: transport, store: secrets, now: now, isTrustedEndpoint: { url in
            if url.scheme?.lowercased() == "https" { return true }
            guard let origin = fixtureOrigin else { return false }
            return url.scheme == origin.scheme && url.host == origin.host && url.port == origin.port
        })
        self.auth = auth
        settings = SettingsRepositoryImpl(fileURL: directory.appendingPathComponent("settings.json"))
        threads = ThreadRepositoryImpl(fileURL: directory.appendingPathComponent("threads.json"), settings: settings, now: now)
        let languageReader = LanguageReader(detector: SystemLanguageDetector())
        backend = LanguageGuardBackend(backend: RoutingBackend(
            credentials: auth,
            exaApi: ExaApiBackend(transport: transport, credentials: auth, now: now),
            exaMcp: ExaMcpBackend(transport: transport, credentials: auth, now: now),
            parallel: ParallelBackend(transport: transport, credentials: auth, now: now),
            brave: BraveBackend(transport: transport, credentials: auth, now: now)
        ), reader: languageReader)
        let resolver = AnswerLanguageResolver(reader: languageReader) { Locale.preferredLanguages }
        engine = ThreadEngineImpl(
            threads: threads, backend: backend, now: now,
            activeProvider: { [weak auth] in auth?.state.value.activeProvider },
            answerLanguage: { query, history in resolver.resolve(query, history: history) },
            backgroundAssertion: { onExpire in BackgroundTaskAssertion().begin(onExpire: onExpire) }
        )
        let web = WebSignInPresenter()
        if let fixtureRouting {
            presenter = FixtureSignInPresenter(routing: fixtureRouting, inner: web)
        } else {
            presenter = web
        }
    }

    /// App-private storage, excluded from backups (the Android app keeps history out of backups too).
    static func dataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var directory = base.appendingPathComponent("Search", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }

    private static func argument(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

/// One UIApplication background task for a running answer. `endBackgroundTask` is called once,
/// either when the answer finishes or from the expiration handler; UIApplication is only touched
/// on the main thread.
private final class BackgroundTaskAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier?
    private var ended = false

    func begin(onExpire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        DispatchQueue.main.async { [self] in
            let id = UIApplication.shared.beginBackgroundTask(withName: "Answer") { [self] in
                onExpire()
                // The engine ends the task itself once the partial answer is saved. This is for when it can't:
                // iOS closes an app that keeps a task much longer.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in end() }
            }
            lock.lock()
            if ended {
                lock.unlock()
                endOnMain(id)
            } else {
                identifier = id
                lock.unlock()
            }
        }
        return { [self] in end() }
    }

    private func end() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let id = identifier
        identifier = nil
        lock.unlock()
        if let id { endOnMain(id) }
    }

    private func endOnMain(_ id: UIBackgroundTaskIdentifier) {
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(id)
        } else {
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(id) }
        }
    }
}

/// Debug fixture runs: provider sign-in pages are opened on the fixture server too.
private struct FixtureSignInPresenter: SignInPresenter {
    let routing: HostRewritingTransport
    let inner: SignInPresenter

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await inner.authenticate(url: routing.rewrite(url) ?? url, callbackScheme: callbackScheme)
    }

    func open(_ url: URL) async {
        await inner.open(routing.rewrite(url) ?? url)
    }
}
