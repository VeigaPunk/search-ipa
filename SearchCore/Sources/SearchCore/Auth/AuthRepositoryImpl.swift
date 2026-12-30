import Foundation

/// Sign-in with several providers at once, one session each: OAuth (dynamic client registration,
/// the provider's page through the `SignInPresenter`) for providers with an `OAuthConfig`, by
/// authorization code + PKCE or by device authorization as its `OAuthFlow` says, or a
/// bring-your-own API key for any provider. Signing in replaces only that provider's session and
/// makes it the active one. The whole `AuthRecord` lives JSON-encoded in the `SecretStore`;
/// `state` mirrors what is stored.
public final class AuthRepositoryImpl: AuthRepository, @unchecked Sendable {
    public let state = StateValue<AuthState>(.loading)
    public let deviceSignIn = StateValue<DeviceSignIn?>(nil)

    /// Refresh when the access token has less than this left (or less than half its lifetime, if shorter).
    static let refreshMarginMs: Int64 = 60_000
    /// An authorization request older than this is not exchanged.
    static let pendingTTLMs: Int64 = 15 * 60_000
    /// RFC 8628 §3.5: every `slow_down` lengthens the polling interval by five seconds.
    static let slowDownMs: Int64 = 5_000
    /// Consecutive network failures while polling before giving up with a connectivity error.
    static let maxNetworkPollFailures = 5
    static let sessionEndingErrors: Set<String> = ["invalid_grant", "invalid_client", "unauthorized_client", "invalid_scope"]

    private let store: SecretStore
    private let now: @Sendable () -> Date
    private let oauth: OAuthClient
    private let keys: ApiKeyValidator
    private let configs: [Provider: OAuthConfig]
    /// Waits the given milliseconds; throws `CancellationError` when the task is cancelled.
    private let sleep: @Sendable (Int64) async throws -> Void

    private let lock = NSLock()
    // Guarded by `lock`.
    private var loaded = false
    /// In-memory copy of the stored record; replaced only after a successful save.
    private var record = AuthRecord()
    /// How often each provider was signed out: a sign-in that began before the latest one stores nothing.
    private var signOuts: [Provider: Int] = [:]
    /// The account sign-in waiting on the user (one at a time).
    private var attempt: SignInAttempt?
    /// The refreshes in flight, each under the tokens it renews: one at a time per session, any number
    /// of providers at once. Unstructured tasks, so a cancelled caller cannot lose a rotated refresh token.
    private var refreshes: [StoredTokens: (id: UUID, task: Task<Credential, Error>)] = [:]

    /// `isTrustedEndpoint` decides which endpoint URLs a provider's OAuth server may hand out
    /// (discovery metadata, device verification pages); https only by default. A debug build routed to
    /// the fixture server may also trust the fixture's origin.
    public convenience init(
        transport: HTTPTransport,
        store: SecretStore,
        now: @escaping @Sendable () -> Date,
        isTrustedEndpoint: @escaping @Sendable (URL) -> Bool = { $0.scheme?.lowercased() == "https" }
    ) {
        self.init(
            transport: transport,
            store: store,
            now: now,
            isTrustedEndpoint: isTrustedEndpoint,
            configs: OAuthConfig.defaults,
            sleep: { millis in
                let (nanos, overflow) = UInt64(max(0, millis)).multipliedReportingOverflow(by: 1_000_000)
                try await Task.sleep(nanoseconds: overflow ? .max : nanos)
            }
        )
    }

    init(
        transport: HTTPTransport,
        store: SecretStore,
        now: @escaping @Sendable () -> Date,
        isTrustedEndpoint: @escaping @Sendable (URL) -> Bool,
        configs: [Provider: OAuthConfig],
        sleep: @escaping @Sendable (Int64) async throws -> Void
    ) {
        self.store = store
        self.now = now
        oauth = OAuthClient(transport: transport, isTrustedEndpoint: isTrustedEndpoint)
        keys = ApiKeyValidator(transport: transport)
        self.configs = configs
        self.sleep = sleep
    }

    // MARK: Loading

    public func load() async {
        ensureLoaded()
    }

    /// Reads the stored record once; every entry point calls it, so none runs on an unread record.
    /// A record that cannot be read at all means starting signed out, never a crash at launch.
    private func ensureLoaded() {
        locked {
            guard !loaded else { return }
            loaded = true
            var restored = (try? store.read()).flatMap(AuthRecord.decode) ?? AuthRecord()
            // A sign-in in progress does not survive the app: its request is not resumed.
            restored.pending = nil
            restored.device = nil
            record = restored
            state.set(Self.authState(restored))
        }
    }

    // MARK: API key

    public func signInWithApiKey(_ provider: Provider, key: String) async throws -> Session {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw SearchError(.unauthorized, "Enter your \(provider.label) API key.") }
        ensureLoaded()
        let generation = ticket(provider)
        try await keys.validate(provider, key: trimmed)
        var replaced: StoredTokens?
        var superseded: Task<Session, Error>?
        try locked {
            // Signed out of this provider while its key was being checked: the sign-out stands.
            guard signOuts[provider, default: 0] == generation else { throw Self.cancelled() }
            replaced = record.sessions[provider]?.tokens
            try saveLocked(record.signedIn(StoredSession(apiKey: StoredApiKey(provider: provider, key: trimmed))))
            // One sign-in at a time: the key ends the account sign-in waiting on the user.
            superseded = attempt?.markCancelled()
            attempt = nil
        }
        superseded?.cancel()
        revoke(replaced)
        return .apiKey(provider: provider, keyPreview: ApiKeyValidator.keyPreview(trimmed))
    }

    // MARK: Account

    public func signInWithAccount(_ provider: Provider, presenter: SignInPresenter) async throws -> Session {
        let config = try oauthConfig(provider)
        ensureLoaded()
        // Taken before the first request, so a sign-out at any later stage ends this sign-in.
        let attempt = SignInAttempt(provider: provider, generation: ticket(provider))
        let task = Task { () async throws -> Session in
            switch config.flow {
            case let .authorizationCode(redirectURI, _):
                return try await self.authorizeWithRedirect(config, redirectURI: redirectURI, presenter: presenter, attempt: attempt)
            case .deviceCode:
                return try await self.authorizeWithDeviceCode(config, presenter: presenter, attempt: attempt)
            }
        }
        attempt.attach(task)
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            // Ended by a newer sign-in, a sign-out or the caller: whatever the flow was doing, it was cancelled.
            if attempt.isCancelled || Task.isCancelled || error is CancellationError { throw Self.cancelled() }
            if let error = error as? SearchError { throw error }
            throw SearchError(.unknown, "Sign-in failed. Try again.")
        }
    }

    private func authorizeWithRedirect(
        _ config: OAuthConfig,
        redirectURI: String,
        presenter: SignInPresenter,
        attempt: SignInAttempt
    ) async throws -> Session {
        let metadata = try await oauth.metadata(config)
        let pkce = Pkce.generate()
        let stateToken = Pkce.randomToken(bytes: 16)
        var clientId = try await clientFor(config, metadata: metadata, renew: false)
        var url = try oauth.authorizeURL(
            config, redirectURI: redirectURI, metadata: metadata, clientId: clientId, codeChallenge: pkce.challenge, state: stateToken
        )
        let accepted = try await oauth.acceptsAuthorization(config, url: url)
        if !accepted {
            // The provider no longer knows the cached client: register once more. If the request is
            // still refused, the provider's own page tells the user why.
            clientId = try await clientFor(config, metadata: metadata, renew: true)
            url = try oauth.authorizeURL(
                config, redirectURI: redirectURI, metadata: metadata, clientId: clientId, codeChallenge: pkce.challenge, state: stateToken
            )
        }
        let startedAt = nowMillis()
        try startAttempt(attempt)
        defer { endAttempt(attempt) }

        let callback = try await presenter.authenticate(url: url, callbackScheme: OAuthConfig.callbackScheme)
        try Task.checkCancellation()
        // The callback must answer this request: a forged or mismatched `state` is never exchanged.
        guard let params = OAuthRedirectParams.parse(callback), params.state == stateToken else {
            throw SearchError(.unknown, "Sign-in failed. Try again.")
        }
        let provider = config.provider
        if let error = params.error {
            if error == "access_denied" { throw Self.accessDenied(provider) }
            throw SearchError(.unknown, "\(provider.label) couldn't sign you in (\(params.errorDescription ?? error)). Try again.")
        }
        if nowMillis() - startedAt > Self.pendingTTLMs {
            throw SearchError(.unknown, "This sign-in has expired. Start again.")
        }
        guard let code = params.code else {
            throw SearchError(.unknown, "\(provider.label) didn't return a sign-in code. Try again.")
        }
        let response: OAuthTokenResponse
        do {
            response = try await oauth.exchangeCode(
                config,
                tokenEndpoint: metadata.tokenEndpoint,
                clientId: clientId,
                code: code,
                codeVerifier: pkce.verifier,
                redirectURI: redirectURI
            )
        } catch let error as OAuthProtocolError {
            if error.error == "invalid_client" { forgetClient(provider, clientId: clientId) }
            throw Self.couldNotFinish(provider, error)
        }
        return try finish(attempt, response: response, clientId: clientId, metadata: metadata)
    }

    /// Device authorization (RFC 8628): shows the provider's approval page and polls its token
    /// endpoint until the user approves or refuses, the code expires, a newer attempt replaces this
    /// one, or the caller is cancelled.
    private func authorizeWithDeviceCode(_ config: OAuthConfig, presenter: SignInPresenter, attempt: SignInAttempt) async throws -> Session {
        let provider = config.provider
        let metadata = try await oauth.metadata(config)
        guard let endpoint = metadata.deviceAuthorizationEndpoint else { throw SearchError(.unknown, "Sign-in failed. Try again.") }
        var clientId = try await clientFor(config, metadata: metadata, renew: false)
        let grant: DeviceAuthorization
        do {
            grant = try await oauth.requestDeviceCode(config, endpoint: endpoint, clientId: clientId)
        } catch let error as OAuthProtocolError {
            guard error.error == "invalid_client" else { throw Self.couldNotStart(provider, error) }
            // The provider no longer knows the cached client: register once more.
            clientId = try await clientFor(config, metadata: metadata, renew: true)
            do {
                grant = try await oauth.requestDeviceCode(config, endpoint: endpoint, clientId: clientId)
            } catch let again as OAuthProtocolError {
                throw Self.couldNotStart(provider, again)
            }
        }
        let page = grant.verificationURIComplete ?? grant.verificationURI
        guard let pageURL = URL(string: page) else { throw SearchError(.unknown, "Sign-in failed. Try again.") }
        let pending = PendingDeviceAuthorization(
            provider: provider,
            deviceCode: grant.deviceCode,
            userCode: grant.userCode,
            pageUrl: page,
            clientId: clientId,
            tokenEndpoint: metadata.tokenEndpoint,
            revocationEndpoint: metadata.revocationEndpoint,
            intervalMs: Self.millis(seconds: grant.interval),
            expiresAt: millisFromNow(seconds: grant.expiresIn)
        )
        let waiting = DeviceSignIn(
            provider: provider,
            userCode: pending.userCode,
            pageURL: pageURL,
            expiresAt: Date(timeIntervalSince1970: Double(pending.expiresAt) / 1000)
        )
        try startAttempt(attempt)
        deviceSignIn.set(waiting)
        defer {
            endAttempt(attempt)
            deviceSignIn.update { if $0 == waiting { $0 = nil } }
        }
        await presenter.open(pageURL)
        let response = try await awaitApproval(config, pending: pending)
        return try finish(attempt, response: response, clientId: clientId, metadata: metadata)
    }

    /// Polls at the server's interval until it answers with tokens or an answer that ends the sign-in.
    private func awaitApproval(_ config: OAuthConfig, pending: PendingDeviceAuthorization) async throws -> OAuthTokenResponse {
        var interval = pending.intervalMs
        var networkFailures = 0
        while true {
            let left = pending.expiresAt - nowMillis()
            if left <= 0 { throw Self.tookTooLong(pending.provider) }
            try await sleep(min(interval, left))
            try Task.checkCancellation()
            switch try await pollDevice(config, pending: pending) {
            case let .approved(tokens): return tokens
            case .slowDown:
                networkFailures = 0
                interval = Self.saturatingAdd(interval, Self.slowDownMs)
            case .pending:
                networkFailures = 0
            case .network:
                networkFailures += 1
                if networkFailures >= Self.maxNetworkPollFailures {
                    throw SearchError(.network, "Couldn't reach \(config.provider.label). Check your connection and try again.")
                }
            }
        }
    }

    private enum DevicePoll {
        case approved(OAuthTokenResponse)
        case pending
        case slowDown
        case network
    }

    /// One token request for `pending`. Throws `SearchError` for an answer that ends the sign-in.
    private func pollDevice(_ config: OAuthConfig, pending: PendingDeviceAuthorization) async throws -> DevicePoll {
        let provider = pending.provider
        do {
            return .approved(try await oauth.pollDeviceToken(
                config, tokenEndpoint: pending.tokenEndpoint, clientId: pending.clientId, deviceCode: pending.deviceCode
            ))
        } catch let error as OAuthProtocolError {
            switch error.error {
            case "authorization_pending": return .pending
            case "slow_down": return .slowDown
            case "access_denied": throw Self.accessDenied(provider)
            case "expired_token": throw Self.tookTooLong(provider)
            default:
                if error.error == "invalid_client" { forgetClient(provider, clientId: pending.clientId) }
                throw Self.couldNotFinish(provider, error)
            }
        } catch let error as SearchError {
            // A struggling server or too many requests: the code is still good. No connection is
            // returned distinctly so the caller can give up after several in a row.
            switch error.kind {
            case .network: return .network
            case .rateLimited: return .slowDown
            default: return .pending
            }
        }
    }

    /// Stores the account session `response` opens next to the others, unless `attempt` was ended meanwhile.
    private func finish(
        _ attempt: SignInAttempt,
        response: OAuthTokenResponse,
        clientId: String,
        metadata: OAuthServerMetadata
    ) throws -> Session {
        let provider = attempt.provider
        let session = StoredSession(
            tokens: StoredTokens(
                provider: provider,
                accessToken: response.accessToken,
                refreshToken: response.refreshToken,
                expiresAt: expiresAt(response),
                clientId: clientId,
                tokenEndpoint: metadata.tokenEndpoint,
                revocationEndpoint: metadata.revocationEndpoint,
                lifetimeMs: Self.lifetimeMs(response)
            ),
            profile: TokenClaims.profile(response)
        )
        var replaced: StoredTokens?
        try locked {
            guard !attempt.isCancelled, signOuts[provider, default: 0] == attempt.generation else { throw Self.cancelled() }
            replaced = record.sessions[provider]?.tokens
            try saveLocked(record.signedIn(session))
            if self.attempt === attempt { self.attempt = nil }
        }
        revoke(replaced)
        return session.session
    }

    /// Makes `attempt` the only one: an older attempt still waiting ends as cancelled. Throws
    /// `cancelled` when its provider was signed out since it began.
    private func startAttempt(_ attempt: SignInAttempt) throws {
        let older: Task<Session, Error>? = try locked {
            guard !attempt.isCancelled, signOuts[attempt.provider, default: 0] == attempt.generation else { throw Self.cancelled() }
            let older = self.attempt?.markCancelled()
            self.attempt = attempt
            return older
        }
        older?.cancel()
    }

    private func endAttempt(_ attempt: SignInAttempt) {
        locked { if self.attempt === attempt { self.attempt = nil } }
    }

    private func clientFor(_ config: OAuthConfig, metadata: OAuthServerMetadata, renew: Bool) async throws -> String {
        let provider = config.provider
        let cached = locked { record.clients[provider] }
        if !renew, let cached, cached.registrationEndpoint == metadata.registrationEndpoint { return cached.clientId }
        let clientId: String
        do {
            clientId = try await oauth.register(config, registrationEndpoint: metadata.registrationEndpoint)
        } catch let error as OAuthProtocolError {
            throw SearchError(.unknown, "\(provider.label) sign-in isn't possible for this app right now (\(error.description ?? error.error)).")
        }
        try update { current in
            var next = current
            next.clients[provider] = RegisteredClient(clientId: clientId, registrationEndpoint: metadata.registrationEndpoint)
            return next
        }
        return clientId
    }

    /// Drops `provider`'s cached client if it is still `clientId`.
    private func forgetClient(_ provider: Provider, clientId: String) {
        _ = try? update { current in
            guard current.clients[provider]?.clientId == clientId else { return current }
            var next = current
            next.clients[provider] = nil
            return next
        }
    }

    // MARK: Switching and signing out

    public func switchTo(_ provider: Provider) async throws {
        ensureLoaded()
        try update { current in
            guard current.sessions[provider] != nil else { throw Self.notSignedIn(provider) }
            var next = current
            next.active = provider
            return next
        }
    }

    public func signOut(_ provider: Provider) async {
        ensureLoaded()
        // Ends every sign-in to this provider begun before this call, whatever stage it is at.
        let (tokens, ended): (StoredTokens?, Task<Session, Error>?) = locked {
            signOuts[provider, default: 0] += 1
            var ended: Task<Session, Error>?
            if let live = attempt, live.provider == provider {
                ended = live.markCancelled()
                attempt = nil
            }
            let tokens = record.sessions[provider]?.tokens
            let next = record.signedOut(provider)
            do {
                try saveLocked(next)
            } catch {
                // The store refused the write: the sign-out still holds for this run of the app.
                record = next
                state.set(Self.authState(next))
            }
            return (tokens, ended)
        }
        ended?.cancel()
        revoke(tokens)
    }

    /// Revokes `tokens` best-effort, in the background. Exa has a revoke endpoint; Parallel and Brave
    /// have none: their local credentials have already been forgotten.
    private func revoke(_ tokens: StoredTokens?) {
        guard let tokens, let endpoint = tokens.revocationEndpoint else { return }
        let (token, hint) = tokens.refreshToken.map { ($0, "refresh_token") } ?? (tokens.accessToken, "access_token")
        let oauth = self.oauth
        Task.detached {
            await oauth.revoke(revocationEndpoint: endpoint, clientId: tokens.clientId, token: token, tokenTypeHint: hint)
        }
    }

    // MARK: Credentials

    public func credential(forceRefresh: Bool) async throws -> Credential {
        ensureLoaded()
        guard let provider = locked({ record.activeProvider() }) else { throw SearchError.signedOut() }
        return try await current(provider, rejected: nil, forceRefresh: forceRefresh)
    }

    public func credential(for provider: Provider, forceRefresh: Bool) async throws -> Credential {
        try await current(provider, rejected: nil, forceRefresh: forceRefresh)
    }

    public func credential(rejected: Credential) async throws -> Credential {
        try await current(rejected.provider, rejected: rejected, forceRefresh: false)
    }

    private func current(_ provider: Provider, rejected: Credential?, forceRefresh: Bool) async throws -> Credential {
        ensureLoaded()
        enum Next {
            case ready(Credential)
            case wait(Task<Credential, Error>)
        }
        let next: Next = try locked {
            guard let session = record.sessions[provider] else { throw Self.notSignedIn(provider) }
            if let key = session.apiKey { return .ready(.apiKey(provider: key.provider, key: key.key)) }
            guard let latest = session.tokens else { throw SearchError.signedOut() }
            let bearer = Self.bearer(latest)
            // Only the token that was refused needs replacing; a 401 for an older one is already handled.
            if !forceRefresh, rejected != bearer, isFresh(latest) { return .ready(bearer) }
            if let flight = refreshes[latest] { return .wait(flight.task) }
            let id = UUID()
            let task = Task { () async throws -> Credential in
                defer { self.locked { if self.refreshes[latest]?.id == id { self.refreshes[latest] = nil } } }
                return try await self.refresh(latest)
            }
            refreshes[latest] = (id, task)
            return .wait(task)
        }
        switch next {
        case let .ready(credential): return credential
        case let .wait(task): return try await task.value
        }
    }

    private func refresh(_ latest: StoredTokens) async throws -> Credential {
        let provider = latest.provider
        // No refresh token (Parallel never issues one): a refused token cannot be renewed.
        guard let refreshToken = latest.refreshToken else {
            endSession(latest, clearClient: false)
            throw Self.sessionExpired(provider)
        }
        let response: OAuthTokenResponse
        do {
            response = try await oauth.refresh(
                try oauthConfig(provider), tokenEndpoint: latest.tokenEndpoint, clientId: latest.clientId, refreshToken: refreshToken
            )
        } catch let error as OAuthProtocolError {
            if Self.sessionEndingErrors.contains(error.error) || error.status == 401 {
                endSession(latest, clearClient: error.error == "invalid_client")
                throw Self.sessionExpired(provider)
            }
            throw SearchError(.server, "\(provider.label) couldn't renew your session (\(error.error)). Try again in a moment.")
        }
        var renewed = latest
        renewed.accessToken = response.accessToken
        renewed.refreshToken = response.refreshToken ?? refreshToken
        renewed.expiresAt = expiresAt(response)
        renewed.lifetimeMs = Self.lifetimeMs(response)
        let claims = TokenClaims.profile(response)
        var applied = false
        try update { current in
            // Signed out (or signed in afresh) while the refresh was in flight: drop the result.
            guard let session = current.sessions[provider], session.tokens == latest else { return current }
            applied = true
            var next = current
            next.sessions[provider] = StoredSession(tokens: renewed, profile: (session.profile ?? StoredProfile()).merged(with: claims))
            return next
        }
        guard applied else { throw SearchError.signedOut() }
        return Self.bearer(renewed)
    }

    /// Signs out of `failed`'s provider if that session still holds the tokens that failed to refresh.
    private func endSession(_ failed: StoredTokens, clearClient: Bool) {
        let provider = failed.provider
        _ = try? update { current in
            guard current.sessions[provider]?.tokens == failed else { return current }
            var next = current.signedOut(provider)
            if clearClient, current.clients[provider]?.clientId == failed.clientId { next.clients[provider] = nil }
            return next
        }
    }

    // MARK: Storage

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Persists `transform(record)` and then publishes it in memory and in `state`.
    @discardableResult
    private func update(_ transform: (AuthRecord) throws -> AuthRecord) throws -> AuthRecord {
        try locked {
            let next = try transform(record)
            try saveLocked(next)
            return next
        }
    }

    /// Called only under `lock`, so `state` follows the saves in their order.
    private func saveLocked(_ next: AuthRecord) throws {
        guard next != record else { return }
        do {
            try store.write(try next.encoded())
        } catch {
            throw SearchError(.unknown, "Couldn't save your sign-in on this device.")
        }
        record = next
        state.set(Self.authState(next))
    }

    private func ticket(_ provider: Provider) -> Int {
        locked { signOuts[provider, default: 0] }
    }

    private func oauthConfig(_ provider: Provider) throws -> OAuthConfig {
        guard let config = configs[provider] else {
            throw SearchError(.unknown, "\(provider.label) has no account sign-in. Sign in with an API key instead.")
        }
        return config
    }

    // MARK: Time

    private func nowMillis() -> Int64 { epochMillis(now()) }

    /// A short-lived token keeps half its lifetime, so it is not refreshed (and rotated) on every call.
    private func isFresh(_ tokens: StoredTokens) -> Bool {
        let (left, overflow) = tokens.expiresAt.subtractingReportingOverflow(nowMillis())
        if overflow { return tokens.expiresAt > 0 }
        return left > min(Self.refreshMarginMs, (tokens.lifetimeMs ?? .max) / 2)
    }

    private func expiresAt(_ response: OAuthTokenResponse) -> Int64 {
        guard let seconds = response.expiresIn, seconds > 0 else { return .max }
        return millisFromNow(seconds: seconds)
    }

    private static func lifetimeMs(_ response: OAuthTokenResponse) -> Int64? {
        guard let seconds = response.expiresIn, seconds > 0 else { return nil }
        return millis(seconds: seconds)
    }

    /// `seconds` from now as epoch millis, saturating at `Int64.max` instead of overflowing.
    private func millisFromNow(seconds: Int64) -> Int64 {
        Self.saturatingAdd(nowMillis(), Self.millis(seconds: seconds))
    }

    private static func millis(seconds: Int64) -> Int64 {
        let (product, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
        return overflow ? .max : product
    }

    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    // MARK: Mapping

    /// The active provider's session and every signed-in provider's, in `Provider` order.
    static func authState(_ record: AuthRecord) -> AuthState {
        let all = Provider.allCases.compactMap { record.sessions[$0]?.session }
        guard let first = all.first else { return .signedOut }
        let active = all.first { $0.provider == record.activeProvider() } ?? first
        return .signedIn(active: active, sessions: all)
    }

    private static func bearer(_ tokens: StoredTokens) -> Credential {
        .bearer(provider: tokens.provider, accessToken: tokens.accessToken)
    }

    private static func cancelled() -> SearchError { SearchError(.cancelled, "Sign-in was cancelled.") }

    private static func notSignedIn(_ provider: Provider) -> SearchError {
        SearchError(.unauthorized, "You're not signed in to \(provider.label).")
    }

    private static func sessionExpired(_ provider: Provider) -> SearchError {
        SearchError(.unauthorized, "Your \(provider.label) session has expired. Sign in again.")
    }

    private static func accessDenied(_ provider: Provider) -> SearchError {
        SearchError(.unauthorized, "Access to your \(provider.label) account wasn't granted.")
    }

    private static func tookTooLong(_ provider: Provider) -> SearchError {
        SearchError(.unknown, "Signing in to \(provider.label) took too long. Start again.")
    }

    private static func couldNotStart(_ provider: Provider, _ error: OAuthProtocolError) -> SearchError {
        SearchError(.unknown, "\(provider.label) couldn't start signing you in (\(error.description ?? error.error)). Try again.")
    }

    private static func couldNotFinish(_ provider: Provider, _ error: OAuthProtocolError) -> SearchError {
        SearchError(.unknown, "\(provider.label) couldn't finish signing you in (\(error.description ?? error.error)). Try again.")
    }
}

/// One account sign-in attempt. `generation` is how often its provider had been signed out when it
/// began; ending it (newer attempt, key sign-in, sign-out) cancels the task running its flow.
private final class SignInAttempt: @unchecked Sendable {
    let provider: Provider
    let generation: Int
    private let lock = NSLock()
    private var task: Task<Session, Error>?
    private var cancelled = false

    init(provider: Provider, generation: Int) {
        self.provider = provider
        self.generation = generation
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ task: Task<Session, Error>) {
        lock.lock()
        let cancelNow = cancelled
        if !cancelNow { self.task = task }
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    /// Marks the attempt ended and returns the task to cancel once no lock is held.
    func markCancelled() -> Task<Session, Error>? {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        return task
    }
}
