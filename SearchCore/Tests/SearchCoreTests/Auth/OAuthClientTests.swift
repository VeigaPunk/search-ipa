import Foundation
import XCTest
@testable import SearchCore

final class OAuthClientTests: XCTestCase {
    private let providers = AuthFakeProviders()
    private lazy var client = OAuthClient(transport: providers.transport, isTrustedEndpoint: { $0.scheme == "https" })
    private let exa = OAuthConfig.exa
    private let parallel = OAuthConfig.parallel
    private let exaRedirect = "com.searchapk.app:/oauth2redirect"

    // MARK: PKCE

    func testSHA256MatchesFIPSVectors() {
        func hex(_ text: String) -> String { Pkce.sha256(Array(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Two blocks: the padding spills into a second 64-byte block.
        XCTAssertEqual(
            hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
        XCTAssertEqual(hex(String(repeating: "a", count: 1_000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testPkceChallengeMatchesRfc7636Vector() {
        // RFC 7636 Appendix B.
        XCTAssertEqual(Pkce.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let a = Pkce.generate()
        let b = Pkce.generate()
        XCTAssertEqual(a.verifier.count, 43) // 32 random bytes, base64url without padding
        XCTAssertNil(a.verifier.rangeOfCharacter(from: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_").inverted))
        XCTAssertEqual(Pkce.challenge(for: a.verifier), a.challenge)
        XCTAssertNotEqual(a.verifier, b.verifier)
        XCTAssertEqual(Pkce.randomToken(bytes: 16).count, 22)
    }

    func testAccountSignInIsConfiguredForExactlyTheProvidersThatOfferIt() {
        XCTAssertEqual(Set(OAuthConfig.defaults.keys), Set(Provider.allCases.filter(\.supportsAccountSignIn)))
        for (provider, config) in OAuthConfig.defaults { XCTAssertEqual(config.provider, provider) }
    }

    // MARK: Discovery

    func testMetadataEndpointsWinOverTheDefaults() async throws {
        let metadata = try await client.metadata(exa)

        XCTAssertEqual(
            metadata,
            OAuthServerMetadata(
                authorizationEndpoint: "https://auth.exa.ai/oauth/authorize",
                deviceAuthorizationEndpoint: nil,
                tokenEndpoint: "https://auth.exa.ai/oauth/token",
                registrationEndpoint: "https://auth.exa.ai/oauth/register",
                revocationEndpoint: "https://auth.exa.ai/oauth/revoke"
            )
        )
        let request = try XCTUnwrap(providers.transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://auth.exa.ai/.well-known/oauth-authorization-server")
    }

    func testMissingMetadataFallsBackToExaPaths() async throws {
        providers.exaMetadataStatus = 404
        let metadata = try await client.metadata(exa)
        XCTAssertEqual(
            metadata,
            OAuthServerMetadata(
                authorizationEndpoint: "https://auth.exa.ai/oauth/authorize",
                deviceAuthorizationEndpoint: nil,
                tokenEndpoint: "https://auth.exa.ai/api/oauth/token",
                registrationEndpoint: "https://auth.exa.ai/api/oauth/register",
                revocationEndpoint: "https://auth.exa.ai/api/oauth/revoke"
            )
        )
    }

    func testParallelIgnoresTheMetadataDocumentAndUsesItsOwnPaths() async throws {
        let metadata = try await client.metadata(parallel)
        XCTAssertEqual(
            metadata,
            OAuthServerMetadata(
                authorizationEndpoint: nil,
                deviceAuthorizationEndpoint: "https://platform.parallel.ai/getKeys/device/code",
                tokenEndpoint: "https://platform.parallel.ai/getKeys/token",
                registrationEndpoint: "https://platform.parallel.ai/getKeys/register",
                revocationEndpoint: nil
            )
        )
        XCTAssertTrue(providers.transport.requests.isEmpty)

        // A provider with discovery on takes the same document's endpoints (it describes /getServiceKeys/).
        var discovering = parallel
        discovering.discovery = true
        let discovered = try await client.metadata(discovering)
        XCTAssertEqual(discovered.tokenEndpoint, "https://platform.parallel.ai/getServiceKeys/token")
        XCTAssertEqual(discovered.deviceAuthorizationEndpoint, "https://platform.parallel.ai/getServiceKeys/device/code")
        XCTAssertEqual(providers.paths, ["platform.parallel.ai/.well-known/oauth-authorization-server"])
    }

    func testMetadataEndpointsThatAreNotHttpsAreNotUsed() async throws {
        let base = "http://attacker.invalid"
        providers.transport.setHandler { _ in
            authJSON(200, """
                {"authorization_endpoint":"\(base)/authorize","token_endpoint":"\(base)/token",
                 "registration_endpoint":"\(base)/register","revocation_endpoint":"\(base)/revoke"}
                """)
        }
        let metadata = try await client.metadata(exa)
        XCTAssertEqual(metadata.authorizationEndpoint, "https://auth.exa.ai/oauth/authorize")
        XCTAssertEqual(metadata.tokenEndpoint, "https://auth.exa.ai/api/oauth/token")
        XCTAssertEqual(metadata.registrationEndpoint, "https://auth.exa.ai/api/oauth/register")
        XCTAssertEqual(metadata.revocationEndpoint, "https://auth.exa.ai/api/oauth/revoke")

        providers.transport.setHandler { _ in
            authJSON(200, #"{"token_endpoint":"javascript:alert(1)","revocation_endpoint":"not a url"}"#)
        }
        let odd = try await client.metadata(exa)
        XCTAssertEqual(odd.tokenEndpoint, "https://auth.exa.ai/api/oauth/token")
        XCTAssertEqual(odd.revocationEndpoint, "https://auth.exa.ai/api/oauth/revoke")
    }

    func testPlainHttpEndpointsOfATrustedOriginAreUsed() async throws {
        // A debug build routed to the fixture server trusts the fixture's origin.
        providers.transport.setHandler { _ in
            authJSON(200, #"{"token_endpoint":"http://127.0.0.1:8787/auth/api/oauth/token"}"#)
        }
        let fixtureRule = OAuthClient(transport: providers.transport) { url in
            url.scheme == "https" || (url.host == "127.0.0.1" && url.port == 8787)
        }
        let trusted = try await fixtureRule.metadata(exa)
        XCTAssertEqual(trusted.tokenEndpoint, "http://127.0.0.1:8787/auth/api/oauth/token")
        let strict = try await client.metadata(exa)
        XCTAssertEqual(strict.tokenEndpoint, "https://auth.exa.ai/api/oauth/token")
    }

    func testDiscoveryWithoutAConnectionIsANetworkError() async {
        providers.offline = ["auth.exa.ai"]
        let error = await authError { _ = try await self.client.metadata(self.exa) }
        XCTAssertEqual(error, SearchError(.network, "Couldn't reach Exa. Check your connection and try again."))
    }

    // MARK: Registration and authorization

    func testTheAuthorizeURLCarriesEveryRequiredParameter() async throws {
        let metadata = try await client.metadata(exa)
        let url = try client.authorizeURL(
            exa, redirectURI: exaRedirect, metadata: metadata, clientId: "mcp_abc", codeChallenge: "challenge-123", state: "state-xyz"
        )

        XCTAssertEqual(url.host, "auth.exa.ai")
        XCTAssertEqual(url.path, "/oauth/authorize")
        XCTAssertEqual(authQuery(url), [
            "response_type": "code",
            "client_id": "mcp_abc",
            "redirect_uri": "com.searchapk.app:/oauth2redirect",
            "scope": "mcp:tools",
            "state": "state-xyz",
            "code_challenge": "challenge-123",
            "code_challenge_method": "S256",
            "resource": "https://mcp.exa.ai/mcp",
        ])
        // Reserved characters are percent-encoded, as OkHttp does on Android.
        XCTAssertTrue(url.absoluteString.contains("redirect_uri=com.searchapk.app%3A%2Foauth2redirect"), url.absoluteString)
        XCTAssertTrue(url.absoluteString.contains("scope=mcp%3Atools"), url.absoluteString)
    }

    func testRegistrationSendsANativePublicClientBody() async throws {
        let clientId = try await client.register(exa, registrationEndpoint: "https://auth.exa.ai/oauth/register")

        XCTAssertEqual(clientId, "mcp_test_1")
        let request = try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/register").first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.header("Content-Type")?.hasPrefix("application/json"), true)
        XCTAssertEqual(request.header("Accept"), "application/json")
        XCTAssertEqual(request.jsonBody, [
            "client_name": "Search for iOS",
            "redirect_uris": ["com.searchapk.app:/oauth2redirect"],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "scope": "mcp:tools",
            "application_type": "native",
        ])
    }

    func testParallelRegistrationAsksForTheDeviceGrantOnly() async throws {
        let clientId = try await client.register(parallel, registrationEndpoint: "https://platform.parallel.ai/getKeys/register")

        XCTAssertEqual(clientId, "search-for-android-1")
        // Parallel refuses a client without redirect URIs, so the loopback address stands in; nothing uses it.
        XCTAssertEqual(providers.requests("platform.parallel.ai", "/getKeys/register").first?.jsonBody, [
            "client_name": "Search for iOS",
            "redirect_uris": ["http://127.0.0.1"],
            "grant_types": ["urn:ietf:params:oauth:grant-type:device_code"],
            "token_endpoint_auth_method": "none",
            "application_type": "native",
        ])
    }

    func testTheAuthorizePreflightTellsKnownFromUnknownClients() async throws {
        let metadata = try await client.metadata(exa)
        providers.exaRejectedClients = ["mcp_gone"]
        func url(_ clientId: String) throws -> URL {
            try client.authorizeURL(exa, redirectURI: exaRedirect, metadata: metadata, clientId: clientId, codeChallenge: "c", state: "s")
        }
        let known = try await client.acceptsAuthorization(exa, url: try url("mcp_ok"))
        let unknown = try await client.acceptsAuthorization(exa, url: try url("mcp_gone"))
        XCTAssertTrue(known)
        XCTAssertFalse(unknown)

        providers.transport.setHandler { _ in HTTPResponse(status: 503) }
        let error = await authError { _ = try await self.client.acceptsAuthorization(self.exa, url: try url("mcp_ok")) }
        XCTAssertEqual(error, SearchError(.server, "Exa's sign-in service is having trouble. Try again in a moment."))
    }

    // MARK: Tokens

    func testTheTokenExchangeSendsAFormAndParsesTheResponse() async throws {
        providers.exaToken = { _ in authJSON(200, authTokenJSON("at-9", "rt-9", expiresIn: 1800)) }

        let tokens = try await client.exchangeCode(
            exa,
            tokenEndpoint: "https://auth.exa.ai/oauth/token",
            clientId: "mcp_abc",
            code: "code-1",
            codeVerifier: "verifier-1",
            redirectURI: exaRedirect
        )

        XCTAssertEqual(tokens.accessToken, "at-9")
        XCTAssertEqual(tokens.refreshToken, "rt-9")
        XCTAssertEqual(tokens.expiresIn, 1800)
        let request = try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/token").first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.header("Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(request.header("Accept"), "application/json")
        XCTAssertEqual(authForm(request), [
            "grant_type": "authorization_code",
            "code": "code-1",
            "redirect_uri": "com.searchapk.app:/oauth2redirect",
            "client_id": "mcp_abc",
            "code_verifier": "verifier-1",
            "resource": "https://mcp.exa.ai/mcp",
        ])
        XCTAssertNil(request.header("Authorization")) // public client: no secret, no basic auth
    }

    func testDeviceCodeRequestAndPollShapes() async throws {
        let grant = try await client.requestDeviceCode(parallel, endpoint: "https://platform.parallel.ai/getKeys/device/code", clientId: "search-for-android-1")

        XCTAssertEqual(
            grant,
            DeviceAuthorization(
                deviceCode: "dc-1",
                userCode: "WDJB-MJHT",
                verificationURI: "https://platform.parallel.ai/getKeys/device",
                verificationURIComplete: "https://platform.parallel.ai/getKeys/device?user_code=WDJB-MJHT",
                expiresIn: 600,
                interval: 2
            )
        )
        let request = try XCTUnwrap(providers.requests("platform.parallel.ai", "/getKeys/device/code").first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.header("Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(authForm(request), ["client_id": "search-for-android-1", "scope": "key:read"])

        // Not approved yet: the RFC 8628 answer reaches the caller as an OAuth error.
        do {
            _ = try await client.pollDeviceToken(parallel, tokenEndpoint: "https://platform.parallel.ai/getKeys/token", clientId: "search-for-android-1", deviceCode: "dc-1")
            XCTFail("expected OAuthProtocolError")
        } catch let error as OAuthProtocolError {
            XCTAssertEqual(error, OAuthProtocolError(error: "authorization_pending", description: "The user has not yet completed authorization", status: 400))
        }

        providers.deviceToken = { _ in try authApproved() }
        let tokens = try await client.pollDeviceToken(parallel, tokenEndpoint: "https://platform.parallel.ai/getKeys/token", clientId: "search-for-android-1", deviceCode: "dc-1")

        XCTAssertEqual(tokens.accessToken, "parallel-key-1")
        XCTAssertNil(tokens.refreshToken)
        XCTAssertNil(tokens.expiresIn)
        for poll in providers.requests("platform.parallel.ai", "/getKeys/token") {
            XCTAssertEqual(authForm(poll), [
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "device_code": "dc-1",
                "client_id": "search-for-android-1",
            ])
        }
    }

    func testADeviceAuthorizationWithoutIntervalWaitsFiveSecondsAndOneWithoutCodeIsRefused() async throws {
        providers.transport.setHandler { _ in
            authJSON(200, #"{"device_code":"d","user_code":"U","verification_uri":"https://x.example/device","expires_in":"900"}"#)
        }
        let grant = try await client.requestDeviceCode(parallel, endpoint: "https://platform.parallel.ai/getKeys/device/code", clientId: "c")
        XCTAssertEqual(grant, DeviceAuthorization(deviceCode: "d", userCode: "U", verificationURI: "https://x.example/device", verificationURIComplete: nil, expiresIn: 900, interval: 5))

        providers.transport.setHandler { _ in authJSON(200, #"{"user_code":"U","verification_uri":"https://x.example/device","expires_in":900}"#) }
        let error = await authError {
            _ = try await self.client.requestDeviceCode(self.parallel, endpoint: "https://platform.parallel.ai/getKeys/device/code", clientId: "c")
        }
        XCTAssertEqual(error, SearchError(.server, "Parallel's sign-in service sent an unexpected response. Try again."))
    }

    func testDeviceAuthorizationCapsAbsurdExpiryAndInterval() async throws {
        let endpoint = "https://platform.parallel.ai/getKeys/device/code"
        providers.transport.setHandler { _ in
            authJSON(200, #"{"device_code":"d","user_code":"U","verification_uri":"https://x.example/device","expires_in":100000,"interval":86400}"#)
        }
        let capped = try await client.requestDeviceCode(parallel, endpoint: endpoint, clientId: "c")
        XCTAssertEqual(capped.expiresIn, 900)
        XCTAssertEqual(capped.interval, 60)

        providers.transport.setHandler { _ in
            authJSON(200, #"{"device_code":"d","user_code":"U","verification_uri":"https://x.example/device","expires_in":30,"interval":-4}"#)
        }
        let short = try await client.requestDeviceCode(parallel, endpoint: endpoint, clientId: "c")
        XCTAssertEqual(short.expiresIn, 30)
        XCTAssertEqual(short.interval, 5)
    }

    func testAVerificationPageThatIsNotHttpsIsRefusedOrDropped() async throws {
        func answer(_ uri: String, _ complete: String) {
            providers.transport.setHandler { _ in
                authJSON(200, #"{"device_code":"d","user_code":"U","verification_uri":"\#(uri)","verification_uri_complete":"\#(complete)","expires_in":900}"#)
            }
        }
        let endpoint = "https://platform.parallel.ai/getKeys/device/code"
        for uri in ["javascript:alert(1)", "intent://x#Intent;scheme=market;end", "file:///sdcard/x", "http://example.com/device"] {
            answer(uri, "https://x.example/device?user_code=U")
            let error = await authError { _ = try await self.client.requestDeviceCode(self.parallel, endpoint: endpoint, clientId: "c") }
            XCTAssertEqual(error?.kind, .server, uri)

            answer("https://x.example/device", uri)
            let device = try await client.requestDeviceCode(parallel, endpoint: endpoint, clientId: "c")
            XCTAssertEqual(device.verificationURI, "https://x.example/device")
            XCTAssertNil(device.verificationURIComplete, uri)
        }
        answer("https://x.example/device", "https://x.example/device?user_code=U")
        let device = try await client.requestDeviceCode(parallel, endpoint: endpoint, clientId: "c")
        XCTAssertEqual(device.verificationURIComplete, "https://x.example/device?user_code=U")
    }

    func testTokenErrorsAreClassified() async throws {
        let refresh = { try await self.client.refresh(self.exa, tokenEndpoint: "https://auth.exa.ai/oauth/token", clientId: "mcp_abc", refreshToken: "rt") }
        providers.exaToken = { _ in authOAuthError("invalid_grant", "Invalid refresh token") }
        do {
            _ = try await refresh()
            XCTFail("expected OAuthProtocolError")
        } catch let error as OAuthProtocolError {
            XCTAssertEqual(error, OAuthProtocolError(error: "invalid_grant", description: "Invalid refresh token", status: 400))
        }
        let refreshForm = authForm(try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/token").last))
        XCTAssertEqual(refreshForm, ["grant_type": "refresh_token", "refresh_token": "rt", "client_id": "mcp_abc", "resource": "https://mcp.exa.ai/mcp"])

        // A 4xx without an OAuth body still names its status.
        providers.exaToken = { _ in HTTPResponse(status: 401, text: "Unauthorized") }
        do {
            _ = try await refresh()
            XCTFail("expected OAuthProtocolError")
        } catch let error as OAuthProtocolError {
            XCTAssertEqual(error, OAuthProtocolError(error: "http_401", description: nil, status: 401))
        }

        providers.exaToken = { _ in authJSON(503, #"{"error":"unavailable"}"#) }
        let server = await authError { _ = try await refresh() }
        XCTAssertEqual(server, SearchError(.server, "Exa's sign-in service is having trouble. Try again in a moment."))

        providers.exaToken = { _ in HTTPResponse(status: 429) }
        let limited = await authError { _ = try await refresh() }
        XCTAssertEqual(limited, SearchError(.rateLimited, "Too many sign-in attempts. Wait a moment and try again."))

        providers.exaToken = { _ in authJSON(200, #"{"token_type":"Bearer"}"#) }
        let unexpected = await authError { _ = try await refresh() }
        XCTAssertEqual(unexpected, SearchError(.server, "Exa's sign-in service sent an unexpected response. Try again."))

        providers.knowDevice("dc-9", clientId: "c")
        providers.deviceToken = { _ in HTTPResponse(status: 502) }
        let parallelServer = await authError {
            _ = try await self.client.pollDeviceToken(self.parallel, tokenEndpoint: "https://platform.parallel.ai/getKeys/token", clientId: "c", deviceCode: "dc-9")
        }
        XCTAssertEqual(parallelServer?.message, "Parallel's sign-in service is having trouble. Try again in a moment.")
    }

    func testRevocationSendsTheTokenWithItsHint() async throws {
        await client.revoke(revocationEndpoint: "https://auth.exa.ai/oauth/revoke", clientId: "mcp_test", token: "refresh-0", tokenTypeHint: "refresh_token")
        let request = try XCTUnwrap(providers.requests("auth.exa.ai", "/oauth/revoke").first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(authForm(request), ["token": "refresh-0", "token_type_hint": "refresh_token", "client_id": "mcp_test"])

        // Best effort: a failure is swallowed.
        providers.offline = ["auth.exa.ai"]
        await client.revoke(revocationEndpoint: "https://auth.exa.ai/oauth/revoke", clientId: "mcp_test", token: "t", tokenTypeHint: "access_token")
    }

    // MARK: Profile and redirect

    func testTheProfileComesFromJWTClaimsAndToleratesOpaqueTokens() throws {
        let fromJWT = TokenClaims.profile(OAuthTokenResponse(
            accessToken: authJWT(#"{"sub":"u1","name":"Ada Lovelace","email":"ada@example.com","picture":"https://img.example/ada.png"}"#),
            refreshToken: nil,
            expiresIn: nil,
            raw: [:]
        ))
        XCTAssertEqual(fromJWT, StoredProfile(displayName: "Ada Lovelace", email: "ada@example.com", avatarUrl: "https://img.example/ada.png"))

        let raw = try XCTUnwrap(JSON.parse(authTokenJSON("opaque", nil))?.object)
        XCTAssertEqual(TokenClaims.profile(OAuthTokenResponse(accessToken: "opaque-token-value", refreshToken: nil, expiresIn: nil, raw: raw)), StoredProfile())
        XCTAssertNil(TokenClaims.jwtPayload("a.b"))
        XCTAssertEqual(TokenClaims.jwtPayload(authJWT(#"{"sub":"u1"}"#))?["sub"], "u1")
    }

    func testTheProfileFallsBackThroughIdTokenResponseAndUserFields() {
        let idToken = authJWT(#"{"given_name":"Ada","family_name":"Lovelace","email":"not-an-email"}"#)
        let profile = TokenClaims.profile(OAuthTokenResponse(
            accessToken: "opaque",
            refreshToken: nil,
            expiresIn: nil,
            raw: [
                "id_token": .string(idToken),
                "picture": "http://insecure.example/a.png",
                "user": ["email": "ada@example.com", "avatar_url": "https://img.example/ada.png", "nickname": "ada@example.com"],
            ]
        ))
        XCTAssertEqual(profile, StoredProfile(displayName: "Ada Lovelace", email: "ada@example.com", avatarUrl: "https://img.example/ada.png"))

        let nickname = TokenClaims.profile(OAuthTokenResponse(accessToken: "opaque", refreshToken: nil, expiresIn: nil, raw: ["preferred_username": "ada"]))
        XCTAssertEqual(nickname.displayName, "ada")
    }

    func testRedirectParamsAcceptOnlyThisAppsRedirect() {
        XCTAssertEqual(
            OAuthRedirectParams.parse(authRedirect("code=c%2B1&state=s&error_description=Login%20is%20down")),
            OAuthRedirectParams(code: "c+1", state: "s", error: nil, errorDescription: "Login is down")
        )
        XCTAssertEqual(OAuthRedirectParams.parse(authRedirect("code=&state=s"))?.code, nil)
        XCTAssertNil(OAuthRedirectParams.parse(URL(string: "com.searchapk.app://oauth2redirect?code=c&state=s")!))
        XCTAssertNil(OAuthRedirectParams.parse(URL(string: "com.searchapk.app:/elsewhere?code=c&state=s")!))
        XCTAssertNil(OAuthRedirectParams.parse(URL(string: "https://evil.example/oauth2redirect?code=c&state=s")!))
    }
}
