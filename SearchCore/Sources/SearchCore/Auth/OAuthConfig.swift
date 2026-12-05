import Foundation

/// How the user grants this app access in the browser; every flow is a public client with dynamic registration.
enum OAuthFlow: Equatable, Sendable {
    /// Authorization code + PKCE S256: the provider's page answers through `redirectURI`, which the
    /// web authentication session catches. The authorization endpoint falls back to `authorizationPath`.
    case authorizationCode(redirectURI: String, authorizationPath: String)

    /// Device authorization grant (RFC 8628): the user approves a code on the provider's page while
    /// the app polls the token endpoint. The device authorization endpoint falls back to
    /// `deviceAuthorizationPath`. `registeredRedirectURI` is only sent in the registration, for
    /// servers that refuse to register a client without one; no request of this flow carries it.
    case deviceCode(deviceAuthorizationPath: String, registeredRedirectURI: String)
}

/// How the app uses one provider's OAuth authorization server. With `discovery`, endpoints come from
/// `<issuer>/.well-known/oauth-authorization-server` first and the paths here are the fallback;
/// without it, the paths here are the endpoints.
struct OAuthConfig: Equatable, Sendable {
    var provider: Provider
    var issuer: String
    /// Whether the issuer's metadata document describes the server these paths belong to.
    var discovery: Bool
    var scope: String
    /// RFC 8707 resource indicator for authorization, token and refresh requests; nil when the server takes none.
    var resource: String?
    var flow: OAuthFlow
    var tokenPath: String
    var registrationPath: String
    /// Nil when the provider has no revocation endpoint; one named in the metadata still wins.
    var revocationPath: String?
    /// Whether the server issues refresh tokens; decides the grant types the app registers for.
    var refreshes: Bool

    /// `client_name` this app registers under with every provider.
    static let clientName = "Search for iOS"

    /// RFC 8628 grant type of the device authorization grant.
    static let deviceCodeGrant = "urn:ietf:params:oauth:grant-type:device_code"

    /// Scheme of the redirect URI; the web authentication session returns when it sees it.
    static let callbackScheme = "com.searchapk.app"

    /// Exa: token bound to the Exa MCP server, refreshable and revocable. An unauthenticated GET of
    /// its authorization URL tells a client it knows from one it does not (`OAuthClient.acceptsAuthorization`).
    static let exa = OAuthConfig(
        provider: .exa,
        issuer: "https://auth.exa.ai",
        discovery: true,
        scope: "mcp:tools",
        resource: "https://mcp.exa.ai/mcp",
        flow: .authorizationCode(redirectURI: "com.searchapk.app:/oauth2redirect", authorizationPath: "/oauth/authorize"),
        tokenPath: "/api/oauth/token",
        registrationPath: "/api/oauth/register",
        revocationPath: "/api/oauth/revoke",
        refreshes: true
    )

    /// Parallel: the access token is the user's API key and never expires; there is no refresh grant
    /// and no revocation. Its authorization endpoint only redirects to https URIs, so a native app
    /// signs in with the device grant. Registration still demands a non-empty `redirect_uris`, so the
    /// app names the RFC 8252 loopback address, which no remote site can receive.
    ///
    /// Discovery is off: the metadata document at the issuer root describes a different
    /// authorization server (`/getServiceKeys/`), which refuses the `key:read` scope. The `/getKeys/`
    /// server that issues API keys publishes no document of its own.
    static let parallel = OAuthConfig(
        provider: .parallel,
        issuer: "https://platform.parallel.ai",
        discovery: false,
        scope: "key:read",
        resource: nil,
        flow: .deviceCode(deviceAuthorizationPath: "/getKeys/device/code", registeredRedirectURI: "http://127.0.0.1"),
        tokenPath: "/getKeys/token",
        registrationPath: "/getKeys/register",
        revocationPath: nil,
        refreshes: false
    )

    /// Every provider with account sign-in; exactly those with `Provider.supportsAccountSignIn`.
    static let defaults: [Provider: OAuthConfig] = [.exa: exa, .parallel: parallel]
}
