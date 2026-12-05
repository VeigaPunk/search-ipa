import Foundation

/// Everything the auth layer persists, stored as one JSON record in the `SecretStore` (the Keychain
/// in the app). `sessions` holds one session per signed-in provider; `active` names the one new
/// requests go to. `clients` survives sign-out so the app registers with each provider's
/// authorization server only once per install.
///
/// `pending` and `device` are the Android record's stored sign-in requests, kept so a record in that
/// format round-trips; this port never resumes a sign-in after the app was terminated, so it reads
/// and drops them at launch.
///
/// Decoding follows the Android serializer: a 0.4.0 record (one session at the top level) becomes
/// the only and active session unless `sessions` is present (even empty); whatever names a provider
/// this version does not know is left out instead of making the record unreadable, and so is a
/// session filed under another provider or holding both a key and tokens, or neither.
struct AuthRecord: Equatable, Sendable {
    var sessions: [Provider: StoredSession] = [:]
    var active: Provider?
    var clients: [Provider: RegisteredClient] = [:]
    var pending: PendingAuthorization?
    var device: PendingDeviceAuthorization?

    /// `active`, or the first signed-in provider in `Provider` order should it name none; nil when signed out.
    func activeProvider() -> Provider? {
        if let active, sessions[active] != nil { return active }
        return Provider.allCases.first { sessions[$0] != nil }
    }

    /// `session` replaces any earlier session of its provider, which becomes active.
    func signedIn(_ session: StoredSession) -> AuthRecord {
        var copy = self
        copy.sessions[session.provider] = session
        copy.active = session.provider
        return copy
    }

    /// Without `provider`'s session; when it was active, the first one left in `Provider` order becomes active.
    func signedOut(_ provider: Provider) -> AuthRecord {
        var copy = self
        copy.sessions[provider] = nil
        if let active = copy.active, copy.sessions[active] != nil { return copy }
        copy.active = Provider.allCases.first { copy.sessions[$0] != nil }
        return copy
    }
}

/// One provider's session: exactly one of `apiKey` and `tokens`; `profile` goes with `tokens`.
struct StoredSession: Equatable, Sendable, Codable {
    var apiKey: StoredApiKey?
    var tokens: StoredTokens?
    var profile: StoredProfile?

    init(apiKey: StoredApiKey? = nil, tokens: StoredTokens? = nil, profile: StoredProfile? = nil) {
        self.apiKey = apiKey
        self.tokens = tokens
        self.profile = profile
    }

    var provider: Provider { apiKey?.provider ?? tokens!.provider }

    /// Whether this session holds exactly one credential, and that credential is `provider`'s.
    func isValid(for provider: Provider) -> Bool {
        switch (apiKey, tokens) {
        case let (key?, nil): return key.provider == provider
        case let (nil, tokens?): return tokens.provider == provider
        default: return false
        }
    }

    /// What the UI may see of this session.
    var session: Session {
        if let apiKey { return .apiKey(provider: apiKey.provider, keyPreview: ApiKeyValidator.keyPreview(apiKey.key)) }
        let profile = profile ?? StoredProfile()
        return .account(provider: provider, displayName: profile.displayName, email: profile.email, avatarURL: profile.avatarUrl)
    }
}

/// A key the user pasted, already validated against `provider`'s API.
struct StoredApiKey: Equatable, Sendable, Codable {
    var provider: Provider
    var key: String
}

/// OAuth tokens plus the endpoints and client they belong to, so refresh and revoke need no discovery.
struct StoredTokens: Hashable, Sendable, Codable {
    var provider: Provider
    var accessToken: String
    var refreshToken: String?
    /// Epoch millis; `Int64.max` when the server did not say.
    var expiresAt: Int64
    var clientId: String
    var tokenEndpoint: String
    var revocationEndpoint: String?
    /// The access token's lifetime the server gave, in millis; nil when it did not say.
    var lifetimeMs: Int64?

    init(
        provider: Provider,
        accessToken: String,
        refreshToken: String?,
        expiresAt: Int64,
        clientId: String,
        tokenEndpoint: String,
        revocationEndpoint: String?,
        lifetimeMs: Int64? = nil
    ) {
        self.provider = provider
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientId = clientId
        self.tokenEndpoint = tokenEndpoint
        self.revocationEndpoint = revocationEndpoint
        self.lifetimeMs = lifetimeMs
    }
}

/// Account details found in the token response; any of them may be missing.
struct StoredProfile: Equatable, Sendable, Codable {
    var displayName: String?
    var email: String?
    var avatarUrl: String?

    init(displayName: String? = nil, email: String? = nil, avatarUrl: String? = nil) {
        self.displayName = displayName
        self.email = email
        self.avatarUrl = avatarUrl
    }

    /// `newer`'s fields, falling back to these where it has none.
    func merged(with newer: StoredProfile) -> StoredProfile {
        StoredProfile(
            displayName: newer.displayName ?? displayName,
            email: newer.email ?? email,
            avatarUrl: newer.avatarUrl ?? avatarUrl
        )
    }
}

/// A dynamically registered public client, tied to the registration endpoint that issued it.
struct RegisteredClient: Equatable, Sendable, Codable {
    var clientId: String
    var registrationEndpoint: String
}

/// An authorization request waiting for its redirect (Android record format).
struct PendingAuthorization: Equatable, Sendable, Codable {
    var provider: Provider
    var redirectUri: String
    var state: String
    var codeVerifier: String
    var clientId: String
    var tokenEndpoint: String
    var revocationEndpoint: String?
    /// Epoch millis.
    var createdAt: Int64
}

/// A device authorization (RFC 8628) waiting for the user to approve `userCode` at `pageUrl`.
struct PendingDeviceAuthorization: Equatable, Sendable, Codable {
    var provider: Provider
    var deviceCode: String
    var userCode: String
    /// The page that shows the approval, with `userCode` filled in when the server offers that.
    var pageUrl: String
    var clientId: String
    var tokenEndpoint: String
    var revocationEndpoint: String?
    /// Time to wait between token requests, in millis.
    var intervalMs: Int64
    /// Epoch millis after which the device code is no longer valid.
    var expiresAt: Int64
}

extension AuthRecord: Codable {
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// Only the `provider` field of a credential, so one naming an unknown provider can still be read.
    private struct ProviderName: Decodable {
        var provider: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        var active = (try? c.decodeIfPresent(String.self, forKey: Key("active"))).flatMap(Provider.init(name:))

        var sessions: [Provider: StoredSession] = [:]
        if c.contains(Key("sessions")) {
            if let entries = try? c.nestedContainer(keyedBy: Key.self, forKey: Key("sessions")) {
                for key in entries.allKeys {
                    guard let provider = Provider(name: key.stringValue),
                          let session = try? entries.decode(StoredSession.self, forKey: key),
                          session.isValid(for: provider) else { continue }
                    sessions[provider] = session
                }
            }
        } else {
            // Up to 0.4.0: one session at the top level, which then is the active one.
            let named = ["apiKey", "tokens"].lazy
                .compactMap { (try? c.decodeIfPresent(ProviderName.self, forKey: Key($0)))?.provider }
                .first
            if let named {
                active = Provider(name: named)
                if let provider = active, let session = try? StoredSession(from: decoder), session.isValid(for: provider) {
                    sessions[provider] = session
                }
            }
        }

        var clients: [Provider: RegisteredClient] = [:]
        if let entries = try? c.nestedContainer(keyedBy: Key.self, forKey: Key("clients")) {
            for key in entries.allKeys {
                guard let provider = Provider(name: key.stringValue),
                      let client = try? entries.decode(RegisteredClient.self, forKey: key) else { continue }
                clients[provider] = client
            }
        }

        self.init(
            sessions: sessions,
            active: active,
            clients: clients,
            pending: try? c.decodeIfPresent(PendingAuthorization.self, forKey: Key("pending")),
            device: try? c.decodeIfPresent(PendingDeviceAuthorization.self, forKey: Key("device"))
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(Dictionary(uniqueKeysWithValues: sessions.map { ($0.key.rawValue, $0.value) }), forKey: Key("sessions"))
        try c.encodeIfPresent(active?.rawValue, forKey: Key("active"))
        try c.encode(Dictionary(uniqueKeysWithValues: clients.map { ($0.key.rawValue, $0.value) }), forKey: Key("clients"))
        try c.encodeIfPresent(pending, forKey: Key("pending"))
        try c.encodeIfPresent(device, forKey: Key("device"))
    }

    /// The stored form: compact JSON with sorted keys.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Reads a stored record; nil when `data` is not one.
    static func decode(_ data: Data) -> AuthRecord? {
        try? JSONDecoder().decode(AuthRecord.self, from: data)
    }
}
