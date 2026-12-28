import Foundation

/// A search and answer provider the user can sign in to. Several can be signed in at once, each with
/// one session; one of them is active: the one new questions go to. `allCases` order is the
/// provider order used for lists and for choosing the next active provider.
public enum Provider: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    /// OAuth token → https://mcp.exa.ai/mcp; API key → https://api.exa.ai.
    case exa = "EXA"
    /// OAuth returns the user's API key as the access token; both routes → https://api.parallel.ai.
    case parallel = "PARALLEL"
    /// API key only (Brave has no OAuth); → https://api.search.brave.com.
    case brave = "BRAVE"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .exa: return "Exa"
        case .parallel: return "Parallel"
        case .brave: return "Brave Search"
        }
    }

    /// Whether the provider offers account sign-in.
    public var supportsAccountSignIn: Bool { self != .brave }

    /// Page where the user creates or copies an API key.
    public var apiKeysURL: URL {
        switch self {
        case .exa: return URL(string: "https://dashboard.exa.ai/api-keys")!
        case .parallel: return URL(string: "https://platform.parallel.ai")!
        case .brave: return URL(string: "https://api-dashboard.search.brave.com/app/keys")!
        }
    }

    /// Single-letter monogram used for provider tiles (no provider logos are used).
    public var monogram: String { String(label.prefix(1)) }

    /// Decodes a provider name; nil for one this version does not know.
    public init?(name: String) { self.init(rawValue: name) }
}

/// Who is using the app. Raw secrets never appear here.
public enum Session: Equatable, Sendable, Hashable {
    /// Bring-your-own API key of `provider`; `keyPreview` is e.g. "••••ey".
    case apiKey(provider: Provider, keyPreview: String)
    /// Signed in to a provider account. Profile fields are nil when the provider sends none.
    case account(provider: Provider, displayName: String?, email: String?, avatarURL: String?)

    public var provider: Provider {
        switch self {
        case let .apiKey(provider, _): return provider
        case let .account(provider, _, _, _): return provider
        }
    }
}

public enum AuthState: Equatable, Sendable {
    case loading
    case signedOut
    /// `sessions` has one session per signed-in provider, in `Provider.allCases` order; `active` is one of them.
    case signedIn(active: Session, sessions: [Session])

    public var activeProvider: Provider? {
        if case let .signedIn(active, _) = self { return active.provider }
        return nil
    }

    public var sessions: [Session] {
        if case let .signedIn(_, sessions) = self { return sessions }
        return []
    }
}

/// What a backend attaches to a request. `provider` says whose credential it is.
public enum Credential: Equatable, Sendable {
    /// A key the user pasted.
    case apiKey(provider: Provider, key: String)
    /// An OAuth access token. For `.parallel` it is itself an API key.
    case bearer(provider: Provider, accessToken: String)

    public var provider: Provider {
        switch self {
        case let .apiKey(provider, _): return provider
        case let .bearer(provider, _): return provider
        }
    }

    /// The raw secret, for the provider's auth header.
    public var secret: String {
        switch self {
        case let .apiKey(_, key): return key
        case let .bearer(_, token): return token
        }
    }
}

public enum SearchMode: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case fast = "FAST", search = "SEARCH", pro = "PRO", research = "RESEARCH"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fast: return "Fast"
        case .search: return "Search"
        case .pro: return "Pro"
        case .research: return "Research"
        }
    }

    public var description: String {
        switch self {
        case .fast: return "Quick answers"
        case .search: return "Balanced answers with sources"
        case .pro: return "More sources, more reasoning"
        case .research: return "In-depth multi-step report"
        }
    }
}

public enum Focus: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case web = "WEB", academic = "ACADEMIC", news = "NEWS", social = "SOCIAL", code = "CODE"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .web: return "Web"
        case .academic: return "Academic"
        case .news: return "News"
        case .social: return "Social"
        case .code: return "Code"
        }
    }
}

/// Host of `url` without a leading "www."; the raw string when it has no host.
public func displayDomain(_ url: String) -> String {
    guard let host = URL(string: url)?.host, !host.isEmpty else { return url }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

public struct Source: Codable, Equatable, Sendable, Hashable {
    public var url: String
    public var title: String
    public var favicon: String?
    public var image: String?
    public var publishedDate: String?
    public var author: String?
    public var snippet: String?

    public init(url: String, title: String, favicon: String? = nil, image: String? = nil,
                publishedDate: String? = nil, author: String? = nil, snippet: String? = nil) {
        self.url = url
        self.title = title
        self.favicon = favicon
        self.image = image
        self.publishedDate = publishedDate
        self.author = author
        self.snippet = snippet
    }

    public var domain: String { displayDomain(url) }
}

public enum TurnStatus: String, Codable, Sendable, Hashable {
    case streaming = "STREAMING", complete = "COMPLETE", failed = "FAILED", stopped = "STOPPED"
}

public struct Turn: Codable, Equatable, Sendable, Hashable, Identifiable {
    public var id: String
    public var query: String
    public var mode: SearchMode
    public var focus: Focus
    /// Milliseconds since 1970, like the Android store.
    public var createdAt: Int64
    public var answer: String
    public var sources: [Source]
    public var related: [String]
    public var status: TurnStatus
    /// Progress line shown while streaming, e.g. "Searching the web".
    public var statusMessage: String?
    /// User-facing message when status is failed.
    public var error: String?
    /// The provider this turn was sent to. Nil for a turn stored before this was recorded: such a
    /// turn counts as answered by an unknown provider, never as the active one's.
    public var provider: Provider?

    public init(id: String, query: String, mode: SearchMode, focus: Focus, createdAt: Int64,
                answer: String = "", sources: [Source] = [], related: [String] = [],
                status: TurnStatus = .streaming, statusMessage: String? = nil, error: String? = nil,
                provider: Provider? = nil) {
        self.id = id
        self.query = query
        self.mode = mode
        self.focus = focus
        self.createdAt = createdAt
        self.answer = answer
        self.sources = sources
        self.related = related
        self.status = status
        self.statusMessage = statusMessage
        self.error = error
        self.provider = provider
    }

    private enum CodingKeys: String, CodingKey {
        case id, query, mode, focus, createdAt, answer, sources, related, status, statusMessage, error, provider
    }

    /// Lenient: missing optional fields take their defaults; an unknown provider name reads as nil.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        query = try c.decode(String.self, forKey: .query)
        mode = (try? c.decode(SearchMode.self, forKey: .mode)) ?? .search
        focus = (try? c.decode(Focus.self, forKey: .focus)) ?? .web
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        answer = try c.decodeIfPresent(String.self, forKey: .answer) ?? ""
        sources = try c.decodeIfPresent([Source].self, forKey: .sources) ?? []
        related = try c.decodeIfPresent([String].self, forKey: .related) ?? []
        status = (try? c.decode(TurnStatus.self, forKey: .status)) ?? .complete
        statusMessage = try c.decodeIfPresent(String.self, forKey: .statusMessage)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        provider = (try? c.decodeIfPresent(String.self, forKey: .provider)).flatMap { $0.flatMap(Provider.init(name:)) }
    }
}

public struct SearchThread: Codable, Equatable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var turns: [Turn]
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(id: String, title: String, turns: [Turn], createdAt: Int64, updatedAt: Int64) {
        self.id = id
        self.title = title
        self.turns = turns
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// The language an answer should be written in. The app works it out on the device before a backend
/// is called, so a provider is told the language by name instead of having to infer it.
public struct AnswerLanguage: Equatable, Sendable {
    /// Primary language subtag, e.g. "pt".
    public var code: String
    /// True when the latest question is clearly written in `code`. False when the question is too
    /// short or ambiguous to tell and `code` comes from an earlier question or the device language.
    public var fromQuestion: Bool
    /// Languages an answer may arrive in without being asked for again; always includes `code`.
    public var accepted: Set<String>
    /// The latest question names a language, so the user may be asking for an answer or a
    /// translation in it: the language of what comes back is not checked.
    public var namesLanguage: Bool

    public init(code: String, fromQuestion: Bool, accepted: Set<String>, namesLanguage: Bool) {
        self.code = code
        self.fromQuestion = fromQuestion
        self.accepted = accepted
        self.namesLanguage = namesLanguage
    }

    /// A question clearly written in English.
    public static let english = AnswerLanguage(code: "en", fromQuestion: true, accepted: ["en"], namesLanguage: false)
}

public struct AskRequest: Equatable, Sendable {
    public var query: String
    /// Earlier turns of the same thread, oldest first; empty for a new thread. A backend sends only
    /// the questions of turns another provider answered (see `history(for:)`).
    public var history: [Turn]
    public var mode: SearchMode
    public var focus: Focus
    /// The provider the question goes to, fixed when its turn was created. Nil when none was signed in.
    public var provider: Provider?
    public var language: AnswerLanguage
    /// Second attempt after an answer in the wrong language was discarded: backends state the
    /// language rule first as well as last.
    public var languageRetry = false

    public init(query: String, history: [Turn] = [], mode: SearchMode = .search, focus: Focus = .web, provider: Provider?,
                language: AnswerLanguage = .english) {
        self.query = query
        self.history = history
        self.mode = mode
        self.focus = focus
        self.provider = provider
        self.language = language
    }
}

public enum AnswerEvent: Equatable, Sendable {
    /// Progress line, e.g. "Searching the web", "Reading 8 sources".
    case status(String)
    /// Complete source list so far; replaces any earlier list. Index + 1 is the citation number.
    case sources([Source])
    /// Markdown to append to the answer.
    case textDelta(String)
    /// Markdown to append that the app composed itself (not the provider's model). Asking again
    /// would not change it, so its language is never checked.
    case appText(String)
    /// Suggested follow-up questions (0 to 5).
    case related([String])
}

public enum DiscoverTopic: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case top = "TOP", tech = "TECH", business = "BUSINESS", culture = "CULTURE", sports = "SPORTS"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .top: return "Top"
        case .tech: return "Tech & Science"
        case .business: return "Finance"
        case .culture: return "Arts & Culture"
        case .sports: return "Sports"
        }
    }
}

public struct DiscoverItem: Codable, Equatable, Sendable, Hashable, Identifiable {
    public var title: String
    public var url: String
    public var summary: String?
    public var image: String?
    public var favicon: String?
    public var publishedDate: String?

    public init(title: String, url: String, summary: String? = nil, image: String? = nil,
                favicon: String? = nil, publishedDate: String? = nil) {
        self.title = title
        self.url = url
        self.summary = summary
        self.image = image
        self.favicon = favicon
        self.publishedDate = publishedDate
    }

    public var id: String { url }
    public var domain: String { displayDomain(url) }
}

public enum ThemeMode: String, Codable, CaseIterable, Sendable, Hashable {
    case system = "SYSTEM", light = "LIGHT", dark = "DARK"
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var theme: ThemeMode
    public var defaultMode: SearchMode
    /// Providers whose answers are shown but not kept: never written to the thread store and left
    /// out of exports. Brave Search by default: its API terms allow only transient storage of
    /// results unless the key's plan grants storage rights.
    public var unsavedProviders: Set<Provider>

    public init(theme: ThemeMode = .system, defaultMode: SearchMode = .search, unsavedProviders: Set<Provider> = [.brave]) {
        self.theme = theme
        self.defaultMode = defaultMode
        self.unsavedProviders = unsavedProviders
    }

    /// Whether a turn sent to `provider` is written to the thread store and included in exports. A
    /// turn with no recorded provider predates the setting and is kept.
    public func savesHistory(_ provider: Provider?) -> Bool {
        guard let provider else { return true }
        return !unsavedProviders.contains(provider)
    }

    private enum CodingKeys: String, CodingKey { case theme, defaultMode, unsavedProviders }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        theme = (try? c.decode(ThemeMode.self, forKey: .theme)) ?? .system
        defaultMode = (try? c.decode(SearchMode.self, forKey: .defaultMode)) ?? .search
        if let names = try? c.decode([String].self, forKey: .unsavedProviders) {
            unsavedProviders = Set(names.compactMap(Provider.init(name:)))
        } else {
            unsavedProviders = [.brave]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(theme, forKey: .theme)
        try c.encode(defaultMode, forKey: .defaultMode)
        try c.encode(Provider.allCases.filter(unsavedProviders.contains).map(\.rawValue), forKey: .unsavedProviders)
    }
}

/// The only error type that crosses the data layer boundary. `message` is user-presentable.
public struct SearchError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    public enum Kind: String, Sendable {
        case unauthorized, outOfCredits, rateLimited, network, server, cancelled, unknown
    }

    public var kind: Kind
    public var message: String

    public init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? { message }
    public var description: String { "SearchError(\(kind.rawValue)): \(message)" }

    public static func signedOut() -> SearchError {
        SearchError(.unauthorized, "You're signed out. Sign in to continue.")
    }
}

/// Milliseconds since 1970 for `date`.
public func epochMillis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
