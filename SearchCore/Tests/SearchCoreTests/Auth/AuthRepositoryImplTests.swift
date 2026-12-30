import Foundation
import XCTest
@testable import SearchCore

final class AuthRepositoryImplTests: XCTestCase {
    private let providers = AuthFakeProviders()
    private let clock = AuthTestClock()
    private var store = AuthMemoryStore()

    private let exaKey = "exa-key-0123456789abcdef"
    private let parallelKey = "parallel-key-0123456789"
    private let braveKey = "BSA-brave-key-0123456789"
    private let exaClient = RegisteredClient(clientId: "mcp_test", registrationEndpoint: "https://auth.exa.ai/oauth/register")
    private let parallelClient = RegisteredClient(clientId: "search-for-android-7", registrationEndpoint: "https://platform.parallel.ai/getKeys/register")
    private let exaAccount = Session.account(provider: .exa, displayName: "Ada Lovelace", email: "ada@example.com", avatarURL: nil)
    private let parallelAccount = Session.account(provider: .parallel, displayName: nil, email: nil, avatarURL: nil)
    private var braveSession: Session { .apiKey(provider: .brave, keyPreview: ApiKeyValidator.keyPreview(braveKey)) }
    private let parallelPage = URL(string: "https://platform.parallel.ai/getKeys/device?user_code=WDJB-MJHT")!

    /// Device token requests, as the virtual time (ms since the test began) each was sent at.
    private let pollTimes = PollLog()

    private func repo(_ persisted: AuthMemoryStore? = nil) async -> AuthRepositoryImpl {
        let clock = self.clock
        let repo = AuthRepositoryImpl(
            transport: providers.transport,
            store: persisted ?? store,
            now: { clock.now() },
            isTrustedEndpoint: { $0.scheme == "https" },
            configs: OAuthConfig.defaults,
            sleep: { try await clock.sleep($0) }
        )
        await repo.load()
        return repo
    }

    private func signedIn(expiresAt: Int64, tokenEndpoint: String = "https://auth.exa.ai/oauth/token") -> AuthRecord {
        AuthRecord(
            sessions: [
                .exa: StoredSession(
                    tokens: StoredTokens(
                        provider: .exa,
                        accessToken: "access-0",
                        refreshToken: "refresh-0",
                        expiresAt: expiresAt,
                        clientId: "mcp_test",
                        tokenEndpoint: tokenEndpoint,
                        revocationEndpoint: "https://auth.exa.ai/oauth/revoke"
                    ),
                    profile: StoredProfile(displayName: "Ada Lovelace", email: "ada@example.com")
                ),
            ],
            active: .exa,
            clients: [.exa: exaClient]
        )
    }

    private func parallelSignedIn() -> AuthRecord {
        AuthRecord(
            sessions: [
                .parallel: StoredSession(
                    tokens: StoredTokens(
                        provider: .parallel,
                        accessToken: "parallel-key-1",
                        refreshToken: nil,
                        expiresAt: .max,
                        clientId: "search-for-android-7",
                        tokenEndpoint: "https://platform.parallel.ai/getKeys/token",
                        revocationEndpoint: nil
                    ),
                    profile: StoredProfile()
                ),
            ],
            active: .parallel,
            clients: [.exa: exaClient, .parallel: parallelClient]
        )
    }

    private func keySession(_ provider: Provider, _ key: String) -> StoredSession {
        StoredSession(apiKey: StoredApiKey(provider: provider, key: key))
    }

    /// The Exa account of `signedIn` and a Brave key, with `active` the active one.
    private func exaAccountAndBraveKey(active: Provider, exaExpiresAt: Int64 = authNow + 3_600_000) -> AuthRecord {
        var record = signedIn(expiresAt: exaExpiresAt)
        record.sessions[.brave] = keySession(.brave, braveKey)
        record.active = active
        return record
    }

    /// Parallel answers device token requests with `answers` in turn (the last one repeats); `pollTimes` records them.
    private func devicePolls(_ answers: [@Sendable () throws -> HTTPResponse]) {
        let queue = AnswerQueue(answers)
        let clock = self.clock
        let log = pollTimes
        providers.deviceToken = { _ in
            log.append(clock.elapsed)
            return try queue.next()()
        }
    }

    private func revocation() async -> [String: String]? {
        await authEventually("revocation") { !providers.requests("auth.exa.ai", "/oauth/revoke").isEmpty }
        return providers.requests("auth.exa.ai", "/oauth/revoke").first.map(authForm)
    }

    // MARK: Loading

    func testStateIsLoadingUntilTheStoredSessionsAreRestored() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1)) // expired access tokens still mean signed in
        let repo = AuthRepositoryImpl(transport: providers.transport, store: store, now: { Date() })
        XCTAssertEqual(repo.state.value, .loading)

        await repo.load()

        XCTAssertEqual(repo.state.value, .signedIn(active: exaAccount, sessions: [exaAccount]))
    }

    func testAnUnreadableRecordStartsSignedOut() async {
        try? store.write(Data("not json".utf8))
        let repo = await repo()
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testEverySessionAndTheActiveOneAreRestoredAfterARestart() async throws {
        let before = await repo()
        let exaSession = try await before.signInWithApiKey(.exa, key: exaKey)
        _ = try await before.signInWithApiKey(.brave, key: braveKey)
        try await before.switchTo(.exa)

        // Through the stored JSON, as after the app is relaunched.
        let restarted = await repo(AuthMemoryStore(store.record))

        XCTAssertEqual(restarted.state.value, .signedIn(active: exaSession, sessions: [exaSession, braveSession]))
        let active = try await restarted.credential(forceRefresh: false)
        let brave = try await restarted.credential(for: .brave, forceRefresh: false)
        XCTAssertEqual(active, .apiKey(provider: .exa, key: exaKey))
        XCTAssertEqual(brave, .apiKey(provider: .brave, key: braveKey))
    }

    // MARK: Exa account

    func testExaSignInCompletesThroughTheRedirect() async throws {
        let access = authJWT(#"{"sub":"u1","name":"Ada Lovelace","email":"ada@example.com"}"#)
        providers.exaToken = { _ in authJSON(200, authTokenJSON(access, "refresh-1")) }
        let repo = await repo()
        let presenter = AuthFakePresenter()

        let session = try await repo.signInWithAccount(.exa, presenter: presenter)

        XCTAssertEqual(session, exaAccount)
        XCTAssertEqual(repo.state.value, .signedIn(active: session, sessions: [session]))
        let credential = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(credential, .bearer(provider: .exa, accessToken: access))
        XCTAssertEqual(presenter.callbackSchemes, ["com.searchapk.app"])
        let url = try XCTUnwrap(presenter.authenticated.first)
        let sent = authQuery(url)
        // Discovery, registration, the authorize pre-flight, then the exchange.
        XCTAssertEqual(providers.paths, [
            "auth.exa.ai/.well-known/oauth-authorization-server",
            "auth.exa.ai/oauth/register",
            "auth.exa.ai/oauth/authorize",
            "auth.exa.ai/oauth/token",
        ])
        let form = authForm(try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/token").first))
        XCTAssertEqual(form["code"], "code-1")
        XCTAssertEqual(form["redirect_uri"], "com.searchapk.app:/oauth2redirect")
        XCTAssertEqual(form["resource"], "https://mcp.exa.ai/mcp")
        XCTAssertEqual(sent["code_challenge"], Pkce.challenge(for: try XCTUnwrap(form["code_verifier"])))
        XCTAssertEqual(sent["client_id"], form["client_id"])
        XCTAssertGreaterThanOrEqual(sent["state"]?.count ?? 0, 22)
        let stored = try XCTUnwrap(store.record.sessions[.exa]?.tokens)
        XCTAssertEqual(stored.refreshToken, "refresh-1")
        XCTAssertEqual(stored.expiresAt, authNow + 3_600_000)
        XCTAssertEqual(stored.tokenEndpoint, "https://auth.exa.ai/oauth/token")
        XCTAssertEqual(stored.revocationEndpoint, "https://auth.exa.ai/oauth/revoke")
        XCTAssertNil(store.record.pending)
        XCTAssertTrue(providers.requests(host: "platform.parallel.ai").isEmpty)
    }

    func testTheClientIsRegisteredOnceAndAgainOnlyWhenExaForgetsIt() async throws {
        let repo = await repo()
        let backingOut = AuthFakePresenter(respond: AuthFakePresenter.backOut)

        for _ in 0..<2 { _ = await authError { _ = try await repo.signInWithAccount(.exa, presenter: backingOut) } }
        XCTAssertEqual(backingOut.authenticated.map { authQuery($0)["client_id"] }, ["mcp_test_1", "mcp_test_1"])
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/register").count, 1)

        // Exa no longer knows the cached client: its authorize page refuses it.
        providers.exaRejectedClients = ["mcp_test_1"]
        _ = await authError { _ = try await repo.signInWithAccount(.exa, presenter: backingOut) }
        XCTAssertEqual(authQuery(try XCTUnwrap(backingOut.authenticated.last))["client_id"], "mcp_test_2")
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/register").count, 2)
        XCTAssertEqual(store.record.clients[.exa]?.clientId, "mcp_test_2")
    }

    func testClosingTheSheetCancelsAndKeepsTheClient() async {
        let repo = await repo()

        let error = await authError { _ = try await repo.signInWithAccount(.exa, presenter: AuthFakePresenter(respond: AuthFakePresenter.backOut)) }

        XCTAssertEqual(error, SearchError(.cancelled, "Sign-in was cancelled."))
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertTrue(providers.requests("auth.exa.ai", "/oauth/token").isEmpty)
        // Exa's pre-flight vouched for the client, so a cancel keeps it.
        XCTAssertEqual(store.record.clients[.exa]?.clientId, "mcp_test_1")
    }

    func testACallbackForAnotherRequestIsNeverExchanged() async {
        let repo = await repo()
        let forged = AuthFakePresenter(respond: { _ in authRedirect("code=stolen&state=forged") })

        let error = await authError { _ = try await repo.signInWithAccount(.exa, presenter: forged) }

        XCTAssertEqual(error, SearchError(.unknown, "Sign-in failed. Try again."))
        XCTAssertTrue(providers.requests("auth.exa.ai", "/oauth/token").isEmpty)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testAnErrorRedirectFailsWithAClearMessage() async {
        let repo = await repo()

        let denied = AuthFakePresenter(respond: { authRedirect("error=access_denied&state=\(authQuery($0)["state"] ?? "")") })
        let e1 = await authError { _ = try await repo.signInWithAccount(.exa, presenter: denied) }
        XCTAssertEqual(e1, SearchError(.unauthorized, "Access to your Exa account wasn't granted."))

        let broken = AuthFakePresenter(respond: {
            authRedirect("error=server_error&error_description=Login%20is%20down&state=\(authQuery($0)["state"] ?? "")")
        })
        let e2 = await authError { _ = try await repo.signInWithAccount(.exa, presenter: broken) }
        XCTAssertEqual(e2, SearchError(.unknown, "Exa couldn't sign you in (Login is down). Try again."))

        let noCode = AuthFakePresenter(respond: { authRedirect("state=\(authQuery($0)["state"] ?? "")") })
        let e3 = await authError { _ = try await repo.signInWithAccount(.exa, presenter: noCode) }
        XCTAssertEqual(e3, SearchError(.unknown, "Exa didn't return a sign-in code. Try again."))

        XCTAssertTrue(providers.requests("auth.exa.ai", "/oauth/token").isEmpty)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testAnUnknownClientAtTheExchangeIsForgotten() async {
        providers.exaToken = { _ in authOAuthError("invalid_client", "Unknown client", status: 401) }
        let repo = await repo()

        let error = await authError { _ = try await repo.signInWithAccount(.exa, presenter: AuthFakePresenter()) }

        XCTAssertEqual(error, SearchError(.unknown, "Exa couldn't finish signing you in (Unknown client). Try again."))
        XCTAssertNil(store.record.clients[.exa])
    }

    func testSigningOutEndsTheRedirectSignInWaitingForThePage() async {
        store = AuthMemoryStore(AuthRecord(sessions: [.brave: keySession(.brave, braveKey)], active: .brave))
        let repo = await repo()
        let presenter = AuthFakePresenter(respond: AuthFakePresenter.stayOpen)
        let signIn = Task { try await repo.signInWithAccount(.exa, presenter: presenter) }
        await authEventually("sheet shown") { !presenter.authenticated.isEmpty }

        // Another provider's sign-out leaves the sign-in waiting.
        await repo.signOut(.brave)
        try? await Task.sleep(nanoseconds: 5_000_000)
        XCTAssertFalse(presenter.authenticated.isEmpty)

        await repo.signOut(.exa)

        let error = await authError { _ = try await signIn.value }
        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertTrue(providers.requests("auth.exa.ai", "/oauth/token").isEmpty)
    }

    func testAKeySignInEndsTheAccountSignInWaitingForThePage() async throws {
        let repo = await repo()
        let presenter = AuthFakePresenter(respond: AuthFakePresenter.stayOpen)
        let signIn = Task { try await repo.signInWithAccount(.exa, presenter: presenter) }
        await authEventually("sheet shown") { !presenter.authenticated.isEmpty }

        let key = try await repo.signInWithApiKey(.brave, key: braveKey)

        let error = await authError { _ = try await signIn.value }
        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertEqual(repo.state.value, .signedIn(active: key, sessions: [key]))
    }

    func testAnAccountSignInByRedirectAddsToTheOthers() async throws {
        store = AuthMemoryStore(AuthRecord(sessions: [.brave: keySession(.brave, braveKey)], active: .brave))
        let repo = await repo()

        let exaSession = try await repo.signInWithAccount(.exa, presenter: AuthFakePresenter())

        XCTAssertEqual(exaSession, .account(provider: .exa, displayName: nil, email: nil, avatarURL: nil))
        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession, braveSession]))
        let active = try await repo.credential(forceRefresh: false)
        let brave = try await repo.credential(for: .brave, forceRefresh: false)
        XCTAssertEqual(active, .bearer(provider: .exa, accessToken: "access-1"))
        XCTAssertEqual(brave, .apiKey(provider: .brave, key: braveKey))
    }

    func testBraveHasNoAccountSignIn() async {
        let repo = await repo()
        let presenter = AuthFakePresenter()

        let error = await authError { _ = try await repo.signInWithAccount(.brave, presenter: presenter) }

        XCTAssertEqual(error, SearchError(.unknown, "Brave Search has no account sign-in. Sign in with an API key instead."))
        XCTAssertTrue(presenter.authenticated.isEmpty)
        XCTAssertTrue(presenter.opened.isEmpty)
        XCTAssertTrue(providers.transport.requests.isEmpty)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    // MARK: Parallel account (device grant)

    func testParallelSignInCompletesThroughTheDeviceFlow() async throws {
        devicePolls([{ authPending() }, { authPending() }, { try authApproved() }])
        let repo = await repo()
        let seen = SeenWhileOpen()
        let presenter = AuthFakePresenter(onOpen: { _ in seen.waiting = repo.deviceSignIn.value })

        let session = try await repo.signInWithAccount(.parallel, presenter: presenter)

        // While the page was open, the screen had the code.
        XCTAssertEqual(presenter.opened, [parallelPage])
        XCTAssertEqual(
            seen.waiting,
            DeviceSignIn(provider: .parallel, userCode: "WDJB-MJHT", pageURL: parallelPage, expiresAt: Date(timeIntervalSince1970: Double(authNow + 600_000) / 1000))
        )
        XCTAssertTrue(presenter.authenticated.isEmpty)
        // No discovery: registration, a form-encoded device code request, then polls at the 2 s interval.
        XCTAssertEqual(providers.paths, [
            "platform.parallel.ai/getKeys/register",
            "platform.parallel.ai/getKeys/device/code",
            "platform.parallel.ai/getKeys/token",
            "platform.parallel.ai/getKeys/token",
            "platform.parallel.ai/getKeys/token",
        ])
        let deviceRequest = try XCTUnwrap(providers.requests("platform.parallel.ai", "/getKeys/device/code").first)
        XCTAssertEqual(authForm(deviceRequest), ["client_id": "search-for-android-1", "scope": "key:read"])
        XCTAssertEqual(pollTimes.values, [2_000, 4_000, 6_000])
        for poll in providers.requests("platform.parallel.ai", "/getKeys/token") {
            XCTAssertEqual(authForm(poll), ["grant_type": OAuthConfig.deviceCodeGrant, "device_code": "dc-1", "client_id": "search-for-android-1"])
        }

        // The token is the API key: stored as a session that never expires and has nothing to refresh or revoke.
        XCTAssertEqual(session, parallelAccount)
        XCTAssertEqual(repo.state.value, .signedIn(active: session, sessions: [session]))
        let credential = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(credential, .bearer(provider: .parallel, accessToken: "parallel-key-1"))
        XCTAssertEqual(
            store.record.sessions[.parallel]?.tokens,
            StoredTokens(
                provider: .parallel,
                accessToken: "parallel-key-1",
                refreshToken: nil,
                expiresAt: .max,
                clientId: "search-for-android-1",
                tokenEndpoint: "https://platform.parallel.ai/getKeys/token",
                revocationEndpoint: nil
            )
        )
        XCTAssertNil(store.record.device)
        XCTAssertNil(repo.deviceSignIn.value)
        XCTAssertTrue(providers.requests(host: "auth.exa.ai").isEmpty)
    }

    func testDeviceRefusalsEndTheSignInWithClearMessages() async {
        let repo = await repo()
        let cases: [(HTTPResponse, SearchError)] = [
            (authOAuthError("access_denied", "The user denied the request"), SearchError(.unauthorized, "Access to your Parallel account wasn't granted.")),
            (authOAuthError("expired_token", "The device code has expired"), SearchError(.unknown, "Signing in to Parallel took too long. Start again.")),
            (authOAuthError("invalid_grant", "Device code not found"), SearchError(.unknown, "Parallel couldn't finish signing you in (Device code not found). Try again.")),
        ]
        for (answer, expected) in cases {
            providers.deviceToken = { _ in answer }

            let error = await authError { _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }

            XCTAssertEqual(error, expected)
            XCTAssertNil(repo.deviceSignIn.value)
            XCTAssertEqual(repo.state.value, .signedOut)
        }
        // None of these says the client is unknown: one registration served every attempt.
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/register").count, 1)
        XCTAssertEqual(store.record.clients[.parallel]?.clientId, "search-for-android-1")
    }

    func testSlowDownLengthensTheIntervalAndServerTroubleIsRetried() async throws {
        devicePolls([
            { authOAuthError("slow_down", "Polling too frequently") },
            { authPending() },
            { HTTPResponse(status: 503) },
            { HTTPResponse(status: 429) },
            { try authApproved() },
        ])

        let session = try await repo().signInWithAccount(.parallel, presenter: AuthFakePresenter())

        // 2 s; 7 s after slow_down; a server error keeps the pace; too many requests slows down by 5 s more.
        XCTAssertEqual(pollTimes.values, [2_000, 9_000, 16_000, 23_000, 35_000])
        XCTAssertEqual(session.provider, .parallel)
    }

    func testADroppedConnectionWhilePollingIsRetried() async throws {
        let clock = self.clock
        let log = pollTimes
        providers.deviceToken = { _ in
            log.append(clock.elapsed)
            if clock.elapsed < 4_000 { throw SearchError(.network, "The network connection was lost.") }
            return try authApproved()
        }

        let session = try await repo().signInWithAccount(.parallel, presenter: AuthFakePresenter())

        XCTAssertEqual(session.provider, .parallel)
        XCTAssertEqual(pollTimes.values, [2_000, 4_000])
    }

    func testLosingNetworkAfterTheBrowserOpensFailsWithTheNetworkErrorAfterFivePolls() async {
        providers.deviceExpiresIn = 3_600
        let repo = await repo()
        let providers = self.providers
        let presenter = AuthFakePresenter(onOpen: { _ in providers.offline = ["platform.parallel.ai"] })

        let error = await authError { _ = try await repo.signInWithAccount(.parallel, presenter: presenter) }

        XCTAssertEqual(error, SearchError(.network, "Couldn't reach Parallel. Check your connection and try again."))
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/token").count, 5)
        XCTAssertEqual(clock.elapsed, 10_000)
        XCTAssertNil(repo.deviceSignIn.value)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testNonConsecutiveNetworkFailuresWhilePollingAreRetried() async throws {
        let offline: @Sendable () throws -> HTTPResponse = { throw SearchError(.network, "The network connection was lost.") }
        devicePolls([offline, offline, offline, offline, { authPending() }, offline, offline, offline, offline, { try authApproved() }])
        let repo = await repo()

        let session = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())

        XCTAssertEqual(session.provider, .parallel)
        XCTAssertEqual(pollTimes.values, [2_000, 4_000, 6_000, 8_000, 10_000, 12_000, 14_000, 16_000, 18_000, 20_000])
    }

    func testACodeNobodyApprovesExpires() async {
        providers.deviceExpiresIn = 10
        devicePolls([{ authPending() }])
        let repo = await repo()

        let error = await authError { _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }

        XCTAssertEqual(error, SearchError(.unknown, "Signing in to Parallel took too long. Start again."))
        XCTAssertEqual(pollTimes.values, [2_000, 4_000, 6_000, 8_000, 10_000])
        XCTAssertNil(repo.deviceSignIn.value)
    }

    func testCancellingTheCallerStopsPollingAndClearsTheDeviceSignIn() async {
        devicePolls([{ authPending() }])
        let repo = await repo()
        clock.park(true)
        let signIn = Task { try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }
        await authEventually("waiting for approval") { repo.deviceSignIn.value != nil }

        signIn.cancel()
        let error = await authError { _ = try await signIn.value }

        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertNil(repo.deviceSignIn.value)
        clock.park(false)
        let polls = providers.requests("platform.parallel.ai", "/getKeys/token").count
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/token").count, polls)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testANewAttemptReplacesTheWaitingOne() async throws {
        providers.deviceToken = { request in authForm(request)["device_code"] == "dc-2" ? try authApproved() : authPending() }
        let repo = await repo()
        clock.park(true)
        let first = Task { try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }
        await authEventually("first attempt waiting") { repo.deviceSignIn.value != nil }
        clock.park(false)

        let session = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())

        let error = await authError { _ = try await first.value }
        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertEqual(session.provider, .parallel)
        XCTAssertNil(repo.deviceSignIn.value)
        XCTAssertTrue(providers.requests("platform.parallel.ai", "/getKeys/token").allSatisfy { authForm($0)["device_code"] == "dc-2" })
    }

    func testSigningOutEndsTheDeviceSignInWaitingForApproval() async {
        var record = parallelSignedIn()
        record.sessions[.brave] = keySession(.brave, braveKey)
        store = AuthMemoryStore(record)
        devicePolls([{ authPending() }])
        let repo = await repo()
        clock.park(true)
        let signIn = Task { try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }
        await authEventually("waiting for approval") { repo.deviceSignIn.value != nil }

        // Another provider's sign-out leaves the sign-in waiting.
        await repo.signOut(.brave)
        try? await Task.sleep(nanoseconds: 5_000_000)
        XCTAssertNotNil(repo.deviceSignIn.value)

        await repo.signOut(.parallel)

        let error = await authError { _ = try await signIn.value }
        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertNil(repo.deviceSignIn.value)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testAKeySignInEndsTheDeviceSignInWaitingForApproval() async throws {
        devicePolls([{ authPending() }])
        let repo = await repo()
        clock.park(true)
        let signIn = Task { try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }
        await authEventually("waiting for approval") { repo.deviceSignIn.value != nil }

        let key = try await repo.signInWithApiKey(.parallel, key: parallelKey)

        let error = await authError { _ = try await signIn.value }
        XCTAssertEqual(error?.kind, .cancelled)
        XCTAssertNil(repo.deviceSignIn.value)
        XCTAssertEqual(repo.state.value, .signedIn(active: key, sessions: [key]))
    }

    func testAForcedRefreshEndsAParallelSession() async throws {
        store = AuthMemoryStore(parallelSignedIn())
        let repo = await repo()
        XCTAssertEqual(repo.state.value, .signedIn(active: parallelAccount, sessions: [parallelAccount]))
        // The key never expires, so it is reused without any request.
        let credential = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(credential, .bearer(provider: .parallel, accessToken: "parallel-key-1"))

        let error = await authError { _ = try await repo.credential(forceRefresh: true) }

        XCTAssertEqual(error, SearchError(.unauthorized, "Your Parallel session has expired. Sign in again."))
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertEqual(store.record, AuthRecord(clients: [.exa: exaClient, .parallel: parallelClient]))
        XCTAssertTrue(providers.transport.requests.isEmpty)
        let after = await authError { _ = try await repo.credential(forceRefresh: false) }
        XCTAssertEqual(after?.kind, .unauthorized)
    }

    func testParallelSignOutHasNothingToRevoke() async throws {
        store = AuthMemoryStore(parallelSignedIn())
        let repo = await repo()

        await repo.signOut(.parallel)

        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertTrue(providers.transport.requests.isEmpty)
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertEqual(store.record, AuthRecord(clients: parallelSignedIn().clients))
    }

    // MARK: Client cache

    func testClientsAreCachedPerProviderAndSurviveSignOut() async throws {
        devicePolls([{ try authApproved() }])
        let repo = await repo()

        _ = await authError { _ = try await repo.signInWithAccount(.exa, presenter: AuthFakePresenter(respond: AuthFakePresenter.backOut)) }
        _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())
        await repo.signOut(.parallel)

        XCTAssertEqual(store.record.clients, [
            .exa: RegisteredClient(clientId: "mcp_test_1", registrationEndpoint: "https://auth.exa.ai/oauth/register"),
            .parallel: RegisteredClient(clientId: "search-for-android-1", registrationEndpoint: "https://platform.parallel.ai/getKeys/register"),
        ])

        // Each provider reuses its own client.
        _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())
        XCTAssertEqual(
            providers.requests("platform.parallel.ai", "/getKeys/device/code").map { authForm($0)["client_id"] },
            ["search-for-android-1", "search-for-android-1"]
        )
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/register").count, 1)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/register").count, 1)
    }

    func testAClientParallelNoLongerKnowsIsRegisteredAgain() async throws {
        store = AuthMemoryStore(AuthRecord(clients: [.exa: exaClient, .parallel: parallelClient]))
        providers.parallelRejectedClients = ["search-for-android-7"]
        devicePolls([{ try authApproved() }])
        let repo = await repo()

        _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())

        XCTAssertEqual(
            providers.requests("platform.parallel.ai", "/getKeys/device/code").map { authForm($0)["client_id"] },
            ["search-for-android-7", "search-for-android-1"]
        )
        XCTAssertEqual(store.record.clients[.parallel], RegisteredClient(clientId: "search-for-android-1", registrationEndpoint: "https://platform.parallel.ai/getKeys/register"))
        XCTAssertEqual(store.record.clients[.exa], exaClient)
        XCTAssertEqual(store.record.sessions[.parallel]?.tokens?.clientId, "search-for-android-1")
    }

    func testInvalidClientWhilePollingForgetsOnlyThatProvidersClient() async {
        store = AuthMemoryStore(AuthRecord(clients: [.exa: exaClient, .parallel: parallelClient]))
        providers.knowDevice("dc-1", clientId: "search-for-android-7")
        providers.deviceToken = { _ in authOAuthError("invalid_client", "Unknown client", status: 401) }
        let repo = await repo()

        let error = await authError { _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }

        XCTAssertEqual(error?.message, "Parallel couldn't finish signing you in (Unknown client). Try again.")
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/token").map { authForm($0)["client_id"] }, ["search-for-android-7"])
        XCTAssertEqual(store.record.clients, [.exa: exaClient])
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testARegistrationRefusalExplainsWhy() async {
        providers.transport.setHandler { request in
            request.url.path == "/getKeys/register" ? authOAuthError("invalid_client_metadata", "redirect_uris is required") : HTTPResponse(status: 404)
        }
        let repo = await repo()

        let error = await authError { _ = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter()) }

        XCTAssertEqual(error, SearchError(.unknown, "Parallel sign-in isn't possible for this app right now (redirect_uris is required)."))
    }

    // MARK: Tokens

    func testARefreshRotatesAndStoresTokens() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 30_000)) // inside the 60 s margin
        providers.exaToken = { _ in authJSON(200, authTokenJSON("access-2", "refresh-2", expiresIn: 3600)) }
        let repo = await repo()

        let first = try await repo.credential(forceRefresh: false)
        let second = try await repo.credential(forceRefresh: false)

        XCTAssertEqual(first, .bearer(provider: .exa, accessToken: "access-2"))
        XCTAssertEqual(second, first)
        let request = try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/token").first)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
        XCTAssertEqual(authForm(request), [
            "grant_type": "refresh_token",
            "refresh_token": "refresh-0",
            "client_id": "mcp_test",
            "resource": "https://mcp.exa.ai/mcp",
        ])
        let tokens = try XCTUnwrap(store.record.sessions[.exa]?.tokens)
        XCTAssertEqual(tokens.accessToken, "access-2")
        XCTAssertEqual(tokens.refreshToken, "refresh-2")
        XCTAssertEqual(tokens.expiresAt, authNow + 3_600_000)
        XCTAssertEqual(repo.state.value, .signedIn(active: exaAccount, sessions: [exaAccount]))
    }

    func testAFreshTokenIsReusedUntilForced() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        let repo = await repo()

        let fresh = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(fresh, .bearer(provider: .exa, accessToken: "access-0"))
        XCTAssertTrue(providers.requests("auth.exa.ai", "/oauth/token").isEmpty)

        let forced = try await repo.credential(forceRefresh: true)
        XCTAssertEqual(forced, .bearer(provider: .exa, accessToken: "access-1"))
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
        // A refresh token the server did not rotate is kept.
        providers.exaToken = { _ in authJSON(200, authTokenJSON("access-3", nil)) }
        let again = try await repo.credential(forceRefresh: true)
        XCTAssertEqual(again, .bearer(provider: .exa, accessToken: "access-3"))
        XCTAssertEqual(store.record.sessions[.exa]?.tokens?.refreshToken, "refresh-1")
    }

    private func refreshesForLifetime(_ expiresIn: Int64) async throws -> AuthRepositoryImpl {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1))
        providers.exaToken = { _ in authJSON(200, authTokenJSON("access-1", "refresh-1", expiresIn: expiresIn)) }
        let repo = await repo()
        let first = try await repo.credential(forceRefresh: false)
        // The token just issued is used, not refreshed (and its refresh token rotated) on the next call.
        let second = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(first, .bearer(provider: .exa, accessToken: "access-1"))
        XCTAssertEqual(second, first)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
        return repo
    }

    func testAThirtySecondTokenIsUsedForHalfItsLifetime() async throws {
        let repo = try await refreshesForLifetime(30)
        clock.advance(16_000)
        _ = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 2)
    }

    func testASixtySecondTokenIsUsedForHalfItsLifetime() async throws {
        let repo = try await refreshesForLifetime(60)
        clock.advance(29_000)
        _ = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
        clock.advance(2_000)
        _ = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 2)
    }

    func testAnAbsurdLifetimeSaturatesInsteadOfOverflowing() async throws {
        _ = try await refreshesForLifetime(.max)
        XCTAssertEqual(store.record.sessions[.exa]?.tokens?.expiresAt, .max)
        XCTAssertEqual(store.record.sessions[.exa]?.tokens?.lifetimeMs, .max)
    }

    func testConcurrentCredentialCallsRefreshOnce() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1))
        providers.exaToken = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return authJSON(200, authTokenJSON("access-1", "refresh-1"))
        }
        let repo = await repo()

        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for _ in 0..<8 { group.addTask { try await repo.credential(forceRefresh: false) } }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }

        XCTAssertEqual(results, Array(repeating: .bearer(provider: .exa, accessToken: "access-1"), count: 8))
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
    }

    func testConcurrentForcedRefreshesAfterA401RefreshOnce() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        providers.exaToken = { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return authJSON(200, authTokenJSON("access-1", "refresh-1"))
        }
        let repo = await repo()

        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for _ in 0..<5 { group.addTask { try await repo.credential(forceRefresh: true) } }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }

        XCTAssertEqual(results, Array(repeating: .bearer(provider: .exa, accessToken: "access-1"), count: 5))
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
    }

    func testALate401ForAnAlreadyReplacedTokenDoesNotRefreshAgain() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        let repo = await repo()
        let refused = Credential.bearer(provider: .exa, accessToken: "access-0")

        // Requests A and B both went out with access-0 and both got 401. A's 401 lands first.
        let a = try await repo.credential(rejected: refused)
        // B's 401 (also for access-0) lands after A's refresh finished; access-1 is current and fresh.
        let b = try await repo.credential(rejected: refused)

        XCTAssertEqual(a, .bearer(provider: .exa, accessToken: "access-1"))
        XCTAssertEqual(b, a)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 1)
    }

    func testA401ForTheCurrentTokenStillRefreshes() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        let repo = await repo()
        _ = try await repo.credential(rejected: .bearer(provider: .exa, accessToken: "access-0"))
        providers.exaToken = { _ in authJSON(200, authTokenJSON("access-2", "refresh-2")) }

        let renewed = try await repo.credential(rejected: .bearer(provider: .exa, accessToken: "access-1"))

        XCTAssertEqual(renewed, .bearer(provider: .exa, accessToken: "access-2"))
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 2)
    }

    func testInvalidGrantSignsOutAndKeepsTheClient() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1))
        providers.exaToken = { _ in authOAuthError("invalid_grant", "Invalid refresh token") }
        let repo = await repo()

        let error = await authError { _ = try await repo.credential(forceRefresh: false) }

        XCTAssertEqual(error, SearchError(.unauthorized, "Your Exa session has expired. Sign in again."))
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertEqual(store.record, AuthRecord(clients: [.exa: exaClient]))
        let after = await authError { _ = try await repo.credential(forceRefresh: false) }
        XCTAssertEqual(after, SearchError.signedOut())
    }

    func testAnotherRefusalKeepsTheSessionAndNamesTheError() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1))
        providers.exaToken = { _ in authOAuthError("temporarily_unavailable", "Try later") }
        let repo = await repo()

        let error = await authError { _ = try await repo.credential(forceRefresh: false) }

        XCTAssertEqual(error, SearchError(.server, "Exa couldn't renew your session (temporarily_unavailable). Try again in a moment."))
        XCTAssertEqual(repo.state.value, .signedIn(active: exaAccount, sessions: [exaAccount]))
    }

    func testANetworkFailureDuringRefreshKeepsTheSession() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow - 1))
        providers.offline = ["auth.exa.ai"]
        let repo = await repo()

        let error = await authError { _ = try await repo.credential(forceRefresh: false) }

        XCTAssertEqual(error, SearchError(.network, "Couldn't reach Exa. Check your connection and try again."))
        XCTAssertEqual(repo.state.value, .signedIn(active: exaAccount, sessions: [exaAccount]))
        XCTAssertEqual(store.record.sessions[.exa]?.tokens?.refreshToken, "refresh-0")
    }

    func testSignOutRevokesTheRefreshTokenAndKeepsTheClient() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        let repo = await repo()

        await repo.signOut(.exa)

        let revoked = await revocation()
        XCTAssertEqual(revoked, ["token": "refresh-0", "token_type_hint": "refresh_token", "client_id": "mcp_test"])
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertEqual(store.record, AuthRecord(clients: [.exa: exaClient]))
        let after = await authError { _ = try await repo.credential(forceRefresh: false) }
        XCTAssertEqual(after?.kind, .unauthorized)
    }

    func testAHangingRevocationCannotDelayTheLocalSignOut() async {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        providers.transport.setHandler { _ in
            Thread.sleep(forTimeInterval: 1)
            return HTTPResponse(status: 200)
        }
        let repo = await repo()
        let started = Date()

        await repo.signOut(.exa)

        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertEqual(repo.state.value, .signedOut)
        XCTAssertNil(store.record.sessions[.exa])
    }

    // MARK: API key

    func testAnApiKeyIsTrimmedValidatedAndStored() async throws {
        let repo = await repo()

        let session = try await repo.signInWithApiKey(.exa, key: "  exa-key-0123456789abcdef \n")

        XCTAssertEqual(session, .apiKey(provider: .exa, keyPreview: "••••cdef"))
        XCTAssertEqual(repo.state.value, .signedIn(active: session, sessions: [session]))
        XCTAssertEqual(providers.requests("api.exa.ai", "/websets/v0/teams/me").first?.header("x-api-key"), exaKey)
        let credential = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(credential, .apiKey(provider: .exa, key: exaKey))
        XCTAssertEqual(store.record.sessions[.exa], keySession(.exa, exaKey))
    }

    func testARejectedOrBlankKeyIsNotStored() async {
        let repo = await repo()

        let blank = await authError { _ = try await repo.signInWithApiKey(.exa, key: "   ") }
        XCTAssertEqual(blank, SearchError(.unauthorized, "Enter your Exa API key."))
        XCTAssertTrue(providers.transport.requests.isEmpty)

        providers.exaApiKeyStatus = 401
        let rejected = await authError { _ = try await repo.signInWithApiKey(.exa, key: "bad-key-000000000") }
        XCTAssertEqual(rejected?.kind, .unauthorized)

        XCTAssertNil(store.raw)
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    func testEachProvidersKeyIsCheckedAgainstItsOwnAPI() async throws {
        let repo = await repo()

        let blank = await authError { _ = try await repo.signInWithApiKey(.brave, key: " ") }
        XCTAssertEqual(blank?.message, "Enter your Brave Search API key.")
        let wrongParallel = await authError { _ = try await repo.signInWithApiKey(.parallel, key: "wrong-parallel-key-000") }
        XCTAssertEqual(wrongParallel?.kind, .unauthorized)
        let wrongBrave = await authError { _ = try await repo.signInWithApiKey(.brave, key: "BSA-wrong-key-00000000") }
        XCTAssertEqual(wrongBrave?.kind, .unauthorized)
        XCTAssertEqual(repo.state.value, .signedOut)

        let parallelSession = try await repo.signInWithApiKey(.parallel, key: parallelKey)
        XCTAssertEqual(parallelSession, .apiKey(provider: .parallel, keyPreview: "••••6789"))
        // A pasted key is never refreshed: forcing returns it unchanged.
        let forced = try await repo.credential(forceRefresh: true)
        XCTAssertEqual(forced, .apiKey(provider: .parallel, key: parallelKey))

        let brave = try await repo.signInWithApiKey(.brave, key: braveKey)
        XCTAssertEqual(brave, braveSession)
        XCTAssertEqual(repo.state.value, .signedIn(active: brave, sessions: [parallelSession, brave]))
        let active = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(active, .apiKey(provider: .brave, key: braveKey))
        XCTAssertTrue(providers.requests(host: "api.exa.ai").isEmpty)
    }

    func testAStoreThatRefusesTheWriteFailsTheSignIn() async {
        let repo = await repo()
        store.setFailWrites(true)

        let error = await authError { _ = try await repo.signInWithApiKey(.brave, key: braveKey) }

        XCTAssertEqual(error, SearchError(.unknown, "Couldn't save your sign-in on this device."))
        XCTAssertEqual(repo.state.value, .signedOut)
    }

    // MARK: Several providers

    func testSigningInToAnotherProviderKeepsTheOthersSignedIn() async throws {
        store = AuthMemoryStore(signedIn(expiresAt: authNow + 3_600_000))
        let repo = await repo()

        // Exa account, then a Brave key.
        let brave = try await repo.signInWithApiKey(.brave, key: braveKey)
        XCTAssertEqual(repo.state.value, .signedIn(active: brave, sessions: [exaAccount, brave]))
        let exaCredential = try await repo.credential(for: .exa, forceRefresh: false)
        XCTAssertEqual(exaCredential, .bearer(provider: .exa, accessToken: "access-0"))

        // Then a Parallel account through the device flow.
        devicePolls([{ try authApproved() }])
        let parallel = try await repo.signInWithAccount(.parallel, presenter: AuthFakePresenter())
        XCTAssertEqual(repo.state.value, .signedIn(active: parallel, sessions: [exaAccount, parallel, brave]))
        let active = try await repo.credential(forceRefresh: false)
        let braveCredential = try await repo.credential(for: .brave, forceRefresh: false)
        XCTAssertEqual(active, .bearer(provider: .parallel, accessToken: "parallel-key-1"))
        XCTAssertEqual(braveCredential, .apiKey(provider: .brave, key: braveKey))
        XCTAssertEqual(store.record.active, .parallel)
        XCTAssertEqual(Set(store.record.clients.keys), [.exa, .parallel])
    }

    func testSigningInAgainReplacesOnlyThatProvidersSessionAndRevokesTheReplacedAccount() async throws {
        store = AuthMemoryStore(exaAccountAndBraveKey(active: .brave))
        let repo = await repo()

        let exaSession = try await repo.signInWithApiKey(.exa, key: exaKey)

        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession, braveSession]))
        XCTAssertEqual(store.record.sessions, [.exa: keySession(.exa, exaKey), .brave: keySession(.brave, braveKey)])
        // The replaced account's refresh token is revoked, as on sign-out.
        let revoked = await revocation()
        XCTAssertEqual(revoked, ["token": "refresh-0", "token_type_hint": "refresh_token", "client_id": "mcp_test"])
    }

    func testSwitchingChangesTheActiveProviderAndKeepsTheOthersUsable() async throws {
        let repo = await repo()
        let exaSession = try await repo.signInWithApiKey(.exa, key: exaKey)
        let parallelSession = try await repo.signInWithApiKey(.parallel, key: parallelKey)
        XCTAssertEqual(repo.state.value, .signedIn(active: parallelSession, sessions: [exaSession, parallelSession]))
        _ = try await repo.signInWithApiKey(.brave, key: braveKey)

        try await repo.switchTo(.exa)

        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession, parallelSession, braveSession]))
        let active = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(active, .apiKey(provider: .exa, key: exaKey))
        // Requests that started with another provider keep getting its credential.
        let parallel = try await repo.credential(for: .parallel, forceRefresh: false)
        XCTAssertEqual(parallel, .apiKey(provider: .parallel, key: parallelKey))
        let unchanged = try await repo.credential(rejected: .apiKey(provider: .brave, key: braveKey))
        XCTAssertEqual(unchanged, .apiKey(provider: .brave, key: braveKey))
        XCTAssertEqual(store.record.active, .exa)
    }

    func testSwitchingToAProviderNotSignedInIsRefused() async throws {
        let repo = await repo()
        let exaSession = try await repo.signInWithApiKey(.exa, key: exaKey)

        let error = await authError { try await repo.switchTo(.brave) }

        XCTAssertEqual(error, SearchError(.unauthorized, "You're not signed in to Brave Search."))
        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession]))
        XCTAssertEqual(store.record.active, .exa)
        let brave = await authError { _ = try await repo.credential(for: .brave, forceRefresh: false) }
        XCTAssertEqual(brave?.kind, .unauthorized)
    }

    func testSigningOutOfTheActiveProviderMakesTheFirstOneLeftActive() async throws {
        let repo = await repo()
        let exaSession = try await repo.signInWithApiKey(.exa, key: exaKey)
        _ = try await repo.signInWithApiKey(.brave, key: braveKey)
        _ = try await repo.signInWithApiKey(.parallel, key: parallelKey)

        await repo.signOut(.parallel)

        // Exa comes first in Provider order, though Brave was signed in more recently.
        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession, braveSession]))
        let active = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(active, .apiKey(provider: .exa, key: exaKey))
    }

    func testSigningOutOfAnInactiveProviderKeepsTheActiveOneUntilTheLastIsGone() async throws {
        let repo = await repo()
        let exaSession = try await repo.signInWithApiKey(.exa, key: exaKey)
        _ = try await repo.signInWithApiKey(.parallel, key: parallelKey)
        _ = try await repo.signInWithApiKey(.brave, key: braveKey)

        await repo.signOut(.parallel)
        XCTAssertEqual(repo.state.value, .signedIn(active: braveSession, sessions: [exaSession, braveSession]))

        await repo.signOut(.brave)
        XCTAssertEqual(repo.state.value, .signedIn(active: exaSession, sessions: [exaSession]))

        await repo.signOut(.exa)
        XCTAssertEqual(repo.state.value, .signedOut)
        let error = await authError { _ = try await repo.credential(forceRefresh: false) }
        XCTAssertEqual(error, SearchError.signedOut())
        XCTAssertEqual(store.record, AuthRecord())
    }

    func testAFailedRefreshOfAnInactiveProviderSignsOutOnlyThatOne() async throws {
        store = AuthMemoryStore(exaAccountAndBraveKey(active: .brave, exaExpiresAt: authNow - 1))
        providers.exaToken = { _ in authOAuthError("invalid_grant", "Invalid refresh token") }
        let repo = await repo()

        let error = await authError { _ = try await repo.credential(for: .exa, forceRefresh: false) }

        XCTAssertEqual(error?.message, "Your Exa session has expired. Sign in again.")
        XCTAssertEqual(repo.state.value, .signedIn(active: braveSession, sessions: [braveSession]))
        XCTAssertEqual(Set(store.record.sessions.keys), [.brave])
        XCTAssertEqual(store.record.clients, [.exa: exaClient])
    }

    func testAFailedRefreshOfTheActiveProviderMakesTheNextOneActive() async throws {
        var record = exaAccountAndBraveKey(active: .exa, exaExpiresAt: authNow - 1)
        record.clients[.parallel] = parallelClient
        store = AuthMemoryStore(record)
        providers.exaToken = { _ in authOAuthError("invalid_client", "Unknown client", status: 401) }
        let repo = await repo()

        let error = await authError { _ = try await repo.credential(forceRefresh: false) }

        XCTAssertEqual(error?.kind, .unauthorized)
        XCTAssertEqual(repo.state.value, .signedIn(active: braveSession, sessions: [braveSession]))
        let active = try await repo.credential(forceRefresh: false)
        XCTAssertEqual(active, .apiKey(provider: .brave, key: braveKey))
        // An unknown client is forgotten for its own provider only.
        XCTAssertEqual(store.record.clients, [.parallel: parallelClient])
    }

    func testTwoProvidersRefreshAtTheSameTimeEachOnlyOnce() async throws {
        let bothAsked = DispatchGroup()
        bothAsked.enter()
        bothAsked.enter()
        let arrived = Counter()
        providers.exaToken = { request in
            if arrived.increment() <= 2 { bothAsked.leave() }
            // Each refresh waits for the other's request, so both finish only if they run at once.
            guard bothAsked.wait(timeout: .now() + 5) == .success else { return HTTPResponse(status: 500) }
            let renewed = authForm(request)["client_id"] == "mcp_test" ? "exa-access-1" : "parallel-access-1"
            return authJSON(200, authTokenJSON(renewed, "\(renewed)-refresh"))
        }
        // Parallel issues no refresh token today; here it stands in for any second provider that does.
        var record = signedIn(expiresAt: authNow - 1)
        record.sessions[.parallel] = StoredSession(
            tokens: StoredTokens(
                provider: .parallel,
                accessToken: "parallel-access-0",
                refreshToken: "parallel-refresh-0",
                expiresAt: authNow - 1,
                clientId: "search-for-android-7",
                tokenEndpoint: "https://auth.exa.ai/oauth/token",
                revocationEndpoint: nil
            ),
            profile: StoredProfile()
        )
        store = AuthMemoryStore(record)
        let repo = await repo()

        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for provider in [Provider.exa, .exa, .exa, .parallel, .parallel, .parallel] {
                group.addTask { try await repo.credential(for: provider, forceRefresh: false) }
            }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }

        XCTAssertEqual(results.filter { $0 == .bearer(provider: .exa, accessToken: "exa-access-1") }.count, 3)
        XCTAssertEqual(results.filter { $0 == .bearer(provider: .parallel, accessToken: "parallel-access-1") }.count, 3)
        XCTAssertEqual(providers.requests("auth.exa.ai", "/oauth/token").count, 2)
    }
}

/// Answers in turn, then keeps repeating the last one.
private final class AnswerQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [@Sendable () throws -> HTTPResponse]

    init(_ answers: [@Sendable () throws -> HTTPResponse]) { self.answers = answers }

    func next() -> @Sendable () throws -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

private final class PollLog: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Int64] = []

    func append(_ time: Int64) {
        lock.lock()
        times.append(time)
        lock.unlock()
    }

    var values: [Int64] {
        lock.lock()
        defer { lock.unlock() }
        return times
    }
}

private final class SeenWhileOpen: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceSignIn?

    var waiting: DeviceSignIn? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
