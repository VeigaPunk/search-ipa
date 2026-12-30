import Foundation

/// Endpoints of the authorization server; metadata values win over the issuer-derived defaults.
/// The endpoint of the provider's `OAuthFlow` is always set; the other one only when the metadata names it.
struct OAuthServerMetadata: Equatable, Sendable {
    var authorizationEndpoint: String?
    var deviceAuthorizationEndpoint: String?
    var tokenEndpoint: String
    var registrationEndpoint: String
    var revocationEndpoint: String?
}

/// A successful token endpoint response. `raw` keeps every field for profile extraction.
struct OAuthTokenResponse: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    /// Seconds, when the server sent it.
    var expiresIn: Int64?
    var raw: [String: JSON]
}

/// A device authorization response (RFC 8628 §3.2).
struct DeviceAuthorization: Equatable, Sendable {
    var deviceCode: String
    var userCode: String
    var verificationURI: String
    /// `verificationURI` with the user code filled in, when the server offers one.
    var verificationURIComplete: String?
    /// Seconds until `deviceCode` expires.
    var expiresIn: Int64
    /// Seconds to wait between token requests.
    var interval: Int64
}

/// An OAuth error response (RFC 6749 §5.2) from a 4xx status. Never leaves the auth layer.
struct OAuthProtocolError: Error, Equatable, Sendable {
    var error: String
    var description: String?
    var status: Int
}

/// Talks to a provider's OAuth 2.1 authorization server as described by an `OAuthConfig`: discovery
/// (RFC 8414), dynamic client registration (RFC 7591), authorization code + PKCE, the device
/// authorization grant (RFC 8628), refresh and revocation (RFC 7009).
///
/// Transport failures surface as `SearchError` (network, server, rateLimited); OAuth error bodies as
/// `OAuthProtocolError` so the caller can decide what they mean for the session.
///
/// A URL the server hands out is used only if `isTrustedEndpoint` accepts it: tokens and the PKCE
/// verifier are sent to these endpoints, and the token and revocation endpoints are stored with the session.
struct OAuthClient: Sendable {
    let transport: HTTPTransport
    let isTrustedEndpoint: @Sendable (URL) -> Bool

    /// Revocation is best effort during sign-out, so it may not hold anything up for long.
    static let revokeTimeoutNanos: UInt64 = 5_000_000_000

    /// The server's metadata document; fields it omits or names an untrusted URL in (or an unusable
    /// document) fall back to the provider's known paths. Without `discovery`, the known paths are
    /// used and no document is fetched.
    func metadata(_ config: OAuthConfig) async throws -> OAuthServerMetadata {
        let base = config.issuer.trimmingTrailingSlashes()
        var doc: [String: JSON]?
        if config.discovery {
            let request = HTTPRequest(url: try endpointURL(base + "/.well-known/oauth-authorization-server", config))
            let response = try await send(request, config)
            if response.isSuccess { doc = response.json?.object }
        }
        var authorization: String?
        var device: String?
        switch config.flow {
        case let .authorizationCode(_, path): authorization = base + path
        case let .deviceCode(path, _): device = base + path
        }
        return OAuthServerMetadata(
            authorizationEndpoint: trustedURL(doc, "authorization_endpoint") ?? authorization,
            deviceAuthorizationEndpoint: trustedURL(doc, "device_authorization_endpoint") ?? device,
            tokenEndpoint: trustedURL(doc, "token_endpoint") ?? base + config.tokenPath,
            registrationEndpoint: trustedURL(doc, "registration_endpoint") ?? base + config.registrationPath,
            revocationEndpoint: trustedURL(doc, "revocation_endpoint") ?? config.revocationPath.map { base + $0 }
        )
    }

    /// Registers this app as a native public client for the provider's `OAuthFlow` and returns its `client_id`.
    func register(_ config: OAuthConfig, registrationEndpoint: String) async throws -> String {
        let body: JSON
        switch config.flow {
        case let .authorizationCode(redirectURI, _):
            body = [
                "client_name": .string(OAuthConfig.clientName),
                "redirect_uris": [.string(redirectURI)],
                "grant_types": grantTypes(config, "authorization_code"),
                "response_types": ["code"],
                "token_endpoint_auth_method": "none",
                "scope": .string(config.scope),
                "application_type": "native",
            ]
        case let .deviceCode(_, registeredRedirectURI):
            body = [
                "client_name": .string(OAuthConfig.clientName),
                "redirect_uris": [.string(registeredRedirectURI)],
                "grant_types": grantTypes(config, OAuthConfig.deviceCodeGrant),
                "token_endpoint_auth_method": "none",
                "application_type": "native",
            ]
        }
        let request = HTTPRequest(
            method: "POST",
            url: try endpointURL(registrationEndpoint, config),
            headers: ["Accept": "application/json", "Content-Type": "application/json; charset=utf-8"],
            body: body.data()
        )
        let response = try await execute(request, config)
        guard let clientId = Self.string(response, "client_id") else { throw unexpectedResponse(config) }
        return clientId
    }

    /// The authorization request URL (code flow, PKCE S256, the provider's scope and resource).
    func authorizeURL(
        _ config: OAuthConfig,
        redirectURI: String,
        metadata: OAuthServerMetadata,
        clientId: String,
        codeChallenge: String,
        state: String
    ) throws -> URL {
        guard let endpoint = metadata.authorizationEndpoint,
              var components = URLComponents(string: endpoint) else { throw unexpectedResponse(config) }
        var fields: [(String, String)] = [
            ("response_type", "code"),
            ("client_id", clientId),
            ("redirect_uri", redirectURI),
            ("scope", config.scope),
            ("state", state),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
        ]
        if let resource = config.resource { fields.append(("resource", resource)) }
        let query = String(decoding: formBody(fields), as: UTF8.self)
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            components.percentEncodedQuery = existing + "&" + query
        } else {
            components.percentEncodedQuery = query
        }
        guard let url = components.url else { throw unexpectedResponse(config) }
        return url
    }

    /// Whether the server accepts this authorization request. Exa answers a valid request with a
    /// redirect to its sign-in page and renders an "Invalid authorization request" page (2xx/4xx)
    /// when it does not know the client or its redirect URI. The transport never follows redirects.
    func acceptsAuthorization(_ config: OAuthConfig, url: URL) async throws -> Bool {
        let response = try await send(HTTPRequest(url: url), config)
        switch response.status {
        case 300..<400: return true
        case 500..<600: throw serverError(config)
        default: return false
        }
    }

    /// Exchanges an authorization code for tokens; `redirectURI` is the one the authorization request carried.
    func exchangeCode(
        _ config: OAuthConfig,
        tokenEndpoint: String,
        clientId: String,
        code: String,
        codeVerifier: String,
        redirectURI: String
    ) async throws -> OAuthTokenResponse {
        var form = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientId),
            ("code_verifier", codeVerifier),
        ]
        if let resource = config.resource { form.append(("resource", resource)) }
        return try await tokenRequest(config, tokenEndpoint: tokenEndpoint, form: form)
    }

    /// Starts a device authorization (RFC 8628 §3.1) at `endpoint`. Parallel accepts only a form body
    /// here. An untrusted `verification_uri` is an unexpected response; an untrusted
    /// `verification_uri_complete` is dropped, so the user is sent to `verification_uri`.
    func requestDeviceCode(_ config: OAuthConfig, endpoint: String, clientId: String) async throws -> DeviceAuthorization {
        var form = [("client_id", clientId), ("scope", config.scope)]
        if let resource = config.resource { form.append(("resource", resource)) }
        let request = HTTPRequest(
            method: "POST",
            url: try endpointURL(endpoint, config),
            headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"],
            body: formBody(form)
        )
        let body = try await execute(request, config)
        // The app opens these pages in the browser: a scheme other than the trusted ones could
        // launch another app or fail on the device.
        guard let deviceCode = Self.string(body, "device_code"),
              let userCode = Self.string(body, "user_code"),
              let verificationURI = trustedURL(body, "verification_uri"),
              let expiresIn = Self.int64(body, "expires_in"), expiresIn > 0 else { throw unexpectedResponse(config) }
        // RFC 8628 §3.2: five seconds when the server does not say. Cap both values so a bad
        // server answer cannot keep the flow waiting (or between polls) for hours.
        let interval = Self.int64(body, "interval").flatMap { $0 > 0 ? $0 : nil } ?? 5
        return DeviceAuthorization(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURI: verificationURI,
            verificationURIComplete: trustedURL(body, "verification_uri_complete"),
            expiresIn: min(expiresIn, 900),
            interval: min(interval, 60)
        )
    }

    /// One device access token request (RFC 8628 §3.4). Answers such as `authorization_pending` and
    /// `slow_down` arrive as `OAuthProtocolError`.
    func pollDeviceToken(_ config: OAuthConfig, tokenEndpoint: String, clientId: String, deviceCode: String) async throws -> OAuthTokenResponse {
        var form = [("grant_type", OAuthConfig.deviceCodeGrant), ("device_code", deviceCode), ("client_id", clientId)]
        if let resource = config.resource { form.append(("resource", resource)) }
        return try await tokenRequest(config, tokenEndpoint: tokenEndpoint, form: form)
    }

    /// Uses a refresh token; the response may carry a rotated refresh token.
    func refresh(_ config: OAuthConfig, tokenEndpoint: String, clientId: String, refreshToken: String) async throws -> OAuthTokenResponse {
        var form = [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", clientId)]
        if let resource = config.resource { form.append(("resource", resource)) }
        return try await tokenRequest(config, tokenEndpoint: tokenEndpoint, form: form)
    }

    /// Revokes `token`. Best effort: every failure is ignored and a server slower than five seconds
    /// is abandoned; signing out must not depend on the network, and the token expires on its own.
    func revoke(revocationEndpoint: String, clientId: String, token: String, tokenTypeHint: String) async {
        guard let url = URL(string: revocationEndpoint) else { return }
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: formBody([("token", token), ("token_type_hint", tokenTypeHint), ("client_id", clientId)])
        )
        let transport = self.transport
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await transport.send(request) }
            group.addTask { try? await Task.sleep(nanoseconds: Self.revokeTimeoutNanos) }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: Requests

    private func tokenRequest(_ config: OAuthConfig, tokenEndpoint: String, form: [(String, String)]) async throws -> OAuthTokenResponse {
        let request = HTTPRequest(
            method: "POST",
            url: try endpointURL(tokenEndpoint, config),
            headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"],
            body: formBody(form)
        )
        let body = try await execute(request, config)
        guard let accessToken = Self.string(body, "access_token") else { throw unexpectedResponse(config) }
        return OAuthTokenResponse(
            accessToken: accessToken,
            refreshToken: Self.string(body, "refresh_token"),
            expiresIn: Self.int64(body, "expires_in"),
            raw: body
        )
    }

    /// Sends `request` and returns its JSON object body, mapping every failure to the documented errors.
    private func execute(_ request: HTTPRequest, _ config: OAuthConfig) async throws -> [String: JSON] {
        let response = try await send(request, config)
        let body = response.json?.object
        switch response.status {
        case 200..<300:
            guard let body else { throw unexpectedResponse(config) }
            return body
        case 429:
            throw SearchError(.rateLimited, "Too many sign-in attempts. Wait a moment and try again.")
        case 400..<500:
            throw OAuthProtocolError(
                error: Self.string(body, "error") ?? "http_\(response.status)",
                description: Self.string(body, "error_description"),
                status: response.status
            )
        default:
            throw serverError(config)
        }
    }

    /// The transport's answer; a connectivity failure becomes the provider's network error.
    private func send(_ request: HTTPRequest, _ config: OAuthConfig) async throws -> HTTPResponse {
        do {
            return try await transport.send(request)
        } catch let error as SearchError where error.kind == .network {
            throw networkError(config)
        }
    }

    private func endpointURL(_ text: String, _ config: OAuthConfig) throws -> URL {
        guard let url = URL(string: text) else { throw unexpectedResponse(config) }
        return url
    }

    /// A URL field, unless it is not an http(s) URL `isTrustedEndpoint` accepts.
    private func trustedURL(_ object: [String: JSON]?, _ name: String) -> String? {
        guard let text = Self.string(object, name),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty,
              isTrustedEndpoint(url) else { return nil }
        return text
    }

    private func grantTypes(_ config: OAuthConfig, _ grant: String) -> JSON {
        config.refreshes ? [.string(grant), "refresh_token"] : [.string(grant)]
    }

    /// A non-blank string field, or a number's text.
    static func string(_ object: [String: JSON]?, _ name: String) -> String? {
        switch object?[name] {
        case let .string(text)?:
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        case let .number(value)?:
            return value.rounded(.towardZero) == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        default:
            return nil
        }
    }

    /// A whole number, or a string holding one; saturates instead of overflowing.
    static func int64(_ object: [String: JSON]?, _ name: String) -> Int64? {
        switch object?[name] {
        case let .number(value)?:
            guard value.isFinite, value.rounded(.towardZero) == value else { return nil }
            if value >= 9.2e18 { return .max }
            if value <= -9.2e18 { return .min }
            return Int64(value)
        case let .string(text)?:
            return Int64(text)
        default:
            return nil
        }
    }

    // MARK: Errors

    private func networkError(_ config: OAuthConfig) -> SearchError {
        SearchError(.network, "Couldn't reach \(config.provider.label). Check your connection and try again.")
    }

    private func serverError(_ config: OAuthConfig) -> SearchError {
        SearchError(.server, "\(config.provider.label)'s sign-in service is having trouble. Try again in a moment.")
    }

    private func unexpectedResponse(_ config: OAuthConfig) -> SearchError {
        SearchError(.server, "\(config.provider.label)'s sign-in service sent an unexpected response. Try again.")
    }
}

fileprivate extension String {
    func trimmingTrailingSlashes() -> String {
        var text = self
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

/// Query parameters of an OAuth redirect to this app (`com.searchapk.app:/oauth2redirect?…`).
struct OAuthRedirectParams: Equatable, Sendable {
    var code: String?
    var state: String?
    var error: String?
    var errorDescription: String?

    /// Parses a redirect URL; nil for anything that is not this app's `com.searchapk.app:/oauth2redirect`.
    static func parse(_ url: URL) -> OAuthRedirectParams? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == OAuthConfig.callbackScheme,
              components.percentEncodedHost == nil,
              components.percentEncodedPath == "/oauth2redirect" else { return nil }
        let query = parseForm(components.percentEncodedQuery ?? "")
        func value(_ name: String) -> String? { query[name].flatMap { $0.isEmpty ? nil : $0 } }
        return OAuthRedirectParams(code: value("code"), state: value("state"), error: value("error"), errorDescription: value("error_description"))
    }
}
