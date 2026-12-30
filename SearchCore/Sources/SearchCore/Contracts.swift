import Foundation

/// Where backends get the credential for a request.
public protocol CredentialSource: AnyObject, Sendable {
    /// The active provider's credential, for choosing where a new request (Discover) goes. Refreshes
    /// an expired OAuth access token; `forceRefresh` refreshes even a fresh one. Throws
    /// `SearchError(.unauthorized)` when signed out, or when the provider refuses the refresh for
    /// good (which signs that provider out). A transient refresh failure throws its own kind
    /// (network, rateLimited, server) and keeps the session.
    func credential(forceRefresh: Bool) async throws -> Credential

    /// `provider`'s credential whether or not it is active, so a request keeps its provider when the
    /// user switches while it runs. Same errors as above.
    func credential(for provider: Provider, forceRefresh: Bool) async throws -> Credential

    /// Credential to retry with after the server refused `rejected` (a 401). Refreshes only while
    /// `rejected` is still that provider's stored credential; otherwise returns the current one.
    /// Callers retry once, and only when the returned credential differs from `rejected`.
    func credential(rejected: Credential) async throws -> Credential
}

/// A device sign-in waiting for the user: the provider's page at `pageURL` may ask for `userCode`.
public struct DeviceSignIn: Equatable, Sendable {
    public var provider: Provider
    public var userCode: String
    public var pageURL: URL
    public var expiresAt: Date

    public init(provider: Provider, userCode: String, pageURL: URL, expiresAt: Date) {
        self.provider = provider
        self.userCode = userCode
        self.pageURL = pageURL
        self.expiresAt = expiresAt
    }
}

/// UI services the auth layer needs during an account sign-in. Implemented by the app with
/// `ASWebAuthenticationSession` and `UIApplication.open`.
public protocol SignInPresenter: Sendable {
    /// Shows `url` in a web authentication session and returns the callback URL whose scheme is
    /// `callbackScheme`. Throws `SearchError(.cancelled)` when the user backs out.
    func authenticate(url: URL, callbackScheme: String) async throws -> URL

    /// Opens a provider page (the device-sign-in approval page) in the browser.
    func open(_ url: URL) async
}

/// Raw storage for the auth record. The app stores it in the Keychain, this device only, never
/// backed up or synced.
public protocol SecretStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func delete() throws
}

public protocol AuthRepository: CredentialSource {
    /// Starts as `.loading`, then `.signedOut` or `.signedIn` once the stored sessions are restored.
    var state: StateValue<AuthState> { get }

    /// Non-nil while a device sign-in waits for the user to approve on the provider's page.
    var deviceSignIn: StateValue<DeviceSignIn?> { get }

    /// Restores the stored sessions; called once at launch.
    func load() async

    /// Account sign-in with `provider`: authorization code + PKCE through
    /// `presenter.authenticate` (Exa), or the device authorization grant with the page opened through
    /// `presenter.open` and `deviceSignIn` set while waiting (Parallel; cancel the calling task to
    /// stop waiting). Throws `SearchError(.unknown)` for a provider without account sign-in,
    /// `.cancelled` when the user backs out. On success the session replaces any earlier session of
    /// `provider`, the others stay signed in, and `provider` becomes active.
    func signInWithAccount(_ provider: Provider, presenter: SignInPresenter) async throws -> Session

    /// Validates the key against `provider`'s API, then stores it. Throws
    /// `SearchError(.unauthorized)` for a bad key. On success as for an account sign-in.
    func signInWithApiKey(_ provider: Provider, key: String) async throws -> Session

    /// Makes `provider` the active one. Throws `SearchError(.unauthorized)` when it is not signed in.
    func switchTo(_ provider: Provider) async throws

    /// Signs out of `provider` only (revoking its OAuth token best-effort where supported). When it
    /// was active, the first provider still signed in becomes active; none left → `.signedOut`.
    func signOut(_ provider: Provider) async
}

public protocol SettingsRepository: AnyObject, Sendable {
    var settings: StateValue<AppSettings> { get }
    /// Applies `transform` and persists the result before returning.
    func update(_ transform: @escaping @Sendable (AppSettings) -> AppSettings) async
}

public protocol ThreadRepository: AnyObject, Sendable {
    /// All threads in memory (kept and session-only turns alike), most recently updated first.
    var threads: StateValue<[SearchThread]> { get }

    /// Reads the stored threads; called once at launch.
    func load() async

    func thread(_ id: String) -> SearchThread?
    func upsert(_ thread: SearchThread) async
    func delete(_ id: String) async
    /// Undoes `delete` for `thread`: clears its deleted mark and puts it back in memory and in the
    /// next save. Later `upsert`s for its id apply again.
    func restore(_ thread: SearchThread) async
    func clear() async
    /// Writes what is in memory now instead of with the next save. False when it could not be written.
    @discardableResult
    func flush() async -> Bool
}

/// Runs questions outside any screen so answers keep streaming when the screen changes.
public protocol ThreadEngine: AnyObject, Sendable {
    /// `threadId == nil` starts a new thread. Returns the thread id as soon as the turn is stored.
    /// Throws `SearchError(.unauthorized)` when no provider is signed in.
    func ask(threadId: String?, query: String, mode: SearchMode, focus: Focus) async throws -> String
    /// Stops the running turn of this thread, if any (status becomes `.stopped`, partial text kept).
    func stop(threadId: String)
    /// Re-runs a turn in place with `provider`, which stays inactive if it was; nil asks the provider active now.
    func retry(threadId: String, turnId: String, provider: Provider?) async
    /// Whether this thread has a turn streaming now.
    func isRunning(threadId: String) -> Bool
}

public protocol SearchBackend: Sendable {
    /// Cold stream: emits status / sources / textDelta / related in any order and finishes when the
    /// answer is complete. Cancelling the consumer cancels the network work. Fails only with
    /// `SearchError` (or `CancellationError` after cancellation).
    func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error>

    /// Recent news stories for the Discover feed, newest first. Throws `SearchError`.
    func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem]
}
