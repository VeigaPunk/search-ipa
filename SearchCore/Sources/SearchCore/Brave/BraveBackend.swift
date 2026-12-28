import Foundation

/// Brave Search backend: Answers over `POST /res/v1/chat/completions` (SSE) and web/news search over
/// `GET /res/v1/{web,news}/search` on https://api.search.brave.com, with the key of the Brave session,
/// active or not, so a running answer keeps Brave when the user switches provider.
///
/// A key whose plan refuses Answers is remembered for the life of the process, so later questions
/// from that key go straight to web search. A rejected key (`SUBSCRIPTION_TOKEN_INVALID`) is retried
/// once, and only when `credentials` then gives a different key.
public final class BraveBackend: SearchBackend, @unchecked Sendable {
    private let transport: HTTPTransport
    private let credentials: CredentialSource
    private let now: @Sendable () -> Date
    private let languages: BraveLanguages

    private let lock = NSLock()
    /// API keys whose plan turned out not to include Answers.
    private var answersRefused: Set<String> = []

    public init(transport: HTTPTransport, credentials: CredentialSource, now: @escaping @Sendable () -> Date,
                deviceLanguage: @escaping @Sendable () -> String = { Locale.preferredLanguages.first ?? "en" }) {
        self.transport = transport
        self.credentials = credentials
        self.now = now
        languages = BraveLanguages(deviceTag: deviceLanguage)
    }

    // MARK: SearchBackend

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        answerStream { [self] emit in
            emit(.status(Self.statusSearching))
            do {
                try await withKey { key in
                    if self.isRefused(key) {
                        try await self.searchFallback(key: key, request: request, emit: emit)
                        return
                    }
                    do {
                        try await self.answer(key: key, request: request, emit: emit)
                    } catch BraveSignal.planRefusal {
                        self.markRefused(key)
                        try await self.searchFallback(key: try await self.apiKey(), request: request, emit: emit)
                    }
                }
            } catch {
                throw Self.mapFailure(error)
            }
        }
    }

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] {
        do {
            return try await withKey { key in try await self.news(topic, key: key) }
        } catch {
            throw Self.mapFailure(error)
        }
    }

    // MARK: Answers

    /// Brave documents no list of values for `language`, so a code it rejects must not cost the
    /// answer: a 422 for a request that carried the field is asked once more without it, and the
    /// message's last line then names the language.
    private func answer(key: String, request: AskRequest, emit: @escaping @Sendable (AnswerEvent) -> Void) async throws {
        do {
            try await answer(key: key, request: request, language: BraveLanguages.answerLanguage(request), emit: emit)
        } catch BraveSignal.languageRefusal {
            try await answer(key: key, request: request, language: nil, emit: emit)
        }
    }

    private func answer(key: String, request: AskRequest, language: String?, emit: @escaping @Sendable (AnswerEvent) -> Void) async throws {
        let httpRequest = HTTPRequest(
            method: "POST",
            url: Self.endpoint(Self.answersPath),
            headers: [Self.subscriptionHeader: key, "Accept": "text/event-stream", "Content-Type": "application/json"],
            body: Self.answerBody(request, language: language).data()
        )
        let response = try await transport.stream(httpRequest)
        guard response.isSuccess else {
            let text = try await response.collectText()
            throw Self.chatFailure(BraveErrorInfo(body: text), status: response.status, languageSent: language != nil)
        }
        let state = BraveAnswerState()
        var decoder = SSEDecoder()
        var done = false
        for try await line in response.lines {
            guard let event = decoder.feed(line) else { continue }
            if event.data == Self.done {
                done = true
                break
            }
            try handlePayload(event.data, state: state, emit: emit)
        }
        if !done, let event = decoder.finish() { try handlePayload(event.data, state: state, emit: emit) }
        for piece in state.parser.finish() { handle(piece, state: state, emit: emit) }
        if !state.blindspots.isEmpty {
            // A heading in the answer's language, or a bare rule: an English heading would sit inside every other answer.
            let heading = languages.appText(request.language.code).map { "## " + $0.knowledgeGaps } ?? "---"
            let prefix = (state.textSeen ? "\n\n" : "") + heading + "\n\n"
            emit(.textDelta(prefix + state.blindspots.joined(separator: "\n\n")))
        }
        if !state.textSeen { throw SearchError(.server, "Brave Search didn't return an answer. Try again.") }
    }

    private static func answerBody(_ request: AskRequest, language: String?) -> JSON {
        var body: [String: JSON] = [
            "model": .string(model),
            "stream": true,
            "messages": [["role": "user", "content": .string(answerMessage(request))]],
        ]
        if let language { body["language"] = .string(language) }
        func cited(_ size: String) {
            body["enable_citations"] = true
            body["web_search_options"] = ["search_context_size": .string(size)]
        }
        switch request.mode {
        case .research: body["enable_research"] = true
        case .fast: cited("low")
        case .search: cited("medium")
        case .pro: cited("high")
        }
        return .object(body)
    }

    /// Brave takes exactly one user message and no system message, so the focus preference follows the
    /// question, and then one short line that names the language: the full rule is so much English
    /// that it outweighs a short question. There is no separate related-question request.
    private static func answerMessage(_ request: AskRequest) -> String {
        let preference: String?
        switch request.focus {
        case .web: preference = nil
        case .academic: preference = "Prefer peer-reviewed papers and scholarly sources."
        case .news: preference = "Prefer recent reporting from established news outlets."
        case .social: preference = "Prefer discussions on Reddit, X, Hacker News and forums."
        case .code: preference = "Prefer official documentation, GitHub and Stack Overflow."
        }
        return [LanguageDirective.lead(request), composeQuery(request), preference, LanguageDirective.reminder(request)]
            .compactMap { $0 }.joined(separator: "\n\n")
    }

    private func handlePayload(_ payload: String, state: BraveAnswerState, emit: (AnswerEvent) -> Void) throws {
        if payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || payload == Self.done { return }
        guard let chunk = JSON.parse(payload), chunk.object != nil else { return }
        if let error = chunk["error"], error.object != nil { throw Self.streamFailure(error, state: state) }
        guard let choices = chunk["choices"]?.array else { return }
        for choice in choices {
            guard let content = choice["delta"]?["content"]?.string, !content.isEmpty else { continue }
            for piece in state.parser.feed(content) { handle(piece, state: state, emit: emit) }
        }
    }

    private func handle(_ piece: BraveStreamPiece, state: BraveAnswerState, emit: (AnswerEvent) -> Void) {
        switch piece {
        case let .text(text):
            guard !text.isEmpty else { return }
            emit(.textDelta(text))
            state.textSeen = true
            state.textSent = true
        case let .citation(url, favicon, snippet):
            let number: Int
            if let known = state.urlNumbers[url] {
                number = known
            } else {
                state.sources.append(Source(url: url, title: BraveText.readableTitle(url), favicon: favicon, snippet: snippet))
                number = state.sources.count
                state.urlNumbers[url] = number
                emit(.sources(state.sources))
            }
            emit(.textDelta("[\(number)]"))
            state.textSent = true
        case let .progress(message):
            if !state.textSeen { emit(.status(message)) }
        case let .blindspots(text):
            state.blindspots.append(text)
        }
    }

    // MARK: Web-search fallback

    /// Web search used when the key's plan does not include Answers.
    private func searchFallback(key: String, request: AskRequest, emit: @escaping @Sendable (AnswerEvent) -> Void) async throws {
        var query = [
            ("q", Self.fallbackQuery(request)),
            ("count", String(Self.fallbackResults)),
            ("text_decorations", "false"),
            ("result_filter", "web"),
        ]
        if let language = languages.searchLanguage(request.language.code) { query.append(("search_lang", language)) }
        let url = Self.endpoint(Self.webSearchPath, query: query)
        let response = try await transport.send(Self.getRequest(url, key: key))
        guard response.isSuccess else { throw Self.httpFailure(response, planRefusalMessage: Self.fallbackPlanRefusalMessage) }
        let results = Self.parseWebSources(response.json)
        if !results.isEmpty { emit(.sources(results)) }
        // The app's own listing, not a model's answer: asking again would return it unchanged.
        emit(.appText(Self.fallbackText(results, text: languages.appText(request.language.code), withNotice: !Self.noticeShown(request))))
    }

    /// Whether an earlier turn of the thread is a Brave digest, which carried the notice already. A
    /// turn stored before turns recorded their provider counts too: only this backend writes the notice. It
    /// comes in the answer's language, so every translation of it counts.
    private static func noticeShown(_ request: AskRequest) -> Bool {
        request.history.contains { turn in
            guard turn.provider == .brave || turn.provider == nil else { return false }
            let answer = turn.answer.drop(while: \.isWhitespace)
            return BraveLanguages.introTexts.contains { answer.hasPrefix($0) }
        }
    }

    /// The digest: the notice that explains it unless the thread showed it already, then one line per result.
    /// `text` is nil for a language without a translation: the listing reads the same in any language and stands alone.
    private static func fallbackText(_ results: [Source], text: BraveLanguages.AppText?, withNotice: Bool) -> String {
        let intro: String?
        let body: String
        if results.isEmpty {
            // Without results the sentences are the whole answer, so they fall back to English.
            let sentences = text ?? BraveLanguages.english
            intro = sentences.fallbackIntro
            body = sentences.fallbackNoResults
        } else {
            intro = text?.fallbackIntro
            body = results.enumerated().map { index, source in
                let number = index + 1
                var title = plainDigestText(source.title)
                if title.isEmpty { title = plainDigestText(BraveText.readableTitle(source.url)) }
                var line = "\(number). **\(title)**"
                if let snippet = source.snippet.map(plainDigestText), !snippet.isEmpty { line += " — \(snippet)" }
                return line + " [\(number)]"
            }.joined(separator: "\n")
        }
        guard withNotice, let intro else { return body }
        return "\(intro)\n\n\(body)"
    }

    /// A result's title or snippet as digest text that Markdown reads as plain words, so the only
    /// citation markers in the digest are the ones it appends: brackets become parentheses, backticks
    /// apostrophes, and an asterisk or underscore that could open or close emphasis goes.
    private static func plainDigestText(_ text: String) -> String {
        var out = text.replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "`", with: "'")
        out = BraveText.replace(BraveText.emphasisAsterisk, in: out, with: "")
        out = BraveText.replace(BraveText.emphasisUnderscore, in: out, with: "")
        out = BraveText.collapseWhitespace(out)
        // A trailing backslash would escape the `**` that closes the title.
        while out.hasSuffix("\\") { out.removeLast() }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseWebSources(_ root: JSON?) -> [Source] {
        guard let results = root?["web"]?["results"]?.array else { return [] }
        let sources: [Source] = results.compactMap { result in
            guard result.object != nil, let url = result["url"]?.nonEmptyString else { return nil }
            return Source(
                url: url,
                title: BraveText.clean(result["title"]?.string) ?? BraveText.readableTitle(url),
                favicon: result["meta_url"]?["favicon"]?.nonEmptyString,
                image: result["thumbnail"]?["src"]?.nonEmptyString,
                publishedDate: BraveText.isoDate(result["page_age"]?.nonEmptyString),
                snippet: BraveText.clean(result["description"]?.string).map { BraveText.prefixUTF16($0, maxSnippet) }
            )
        }
        return Array(sources.prefix(fallbackResults))
    }

    // MARK: Discover

    private func news(_ topic: DiscoverTopic, key: String) async throws -> [DiscoverItem] {
        let today = now()
        let url = Self.endpoint(Self.newsSearchPath, query: [
            ("q", Self.topicQuery(topic)),
            ("count", String(Self.newsResults)),
            ("freshness", "\(BraveText.utcDay(today, minusDays: Self.freshnessDays))to\(BraveText.utcDay(today))"),
            ("spellcheck", "false"),
        ])
        let response = try await transport.send(Self.getRequest(url, key: key))
        guard response.isSuccess else { throw Self.httpFailure(response, planRefusalMessage: Self.newsPlanRefusalMessage) }
        let items = try Self.parseNewsItems(response.json)
        let dated: [(offset: Int, item: DiscoverItem, date: Date)] = items.enumerated().map { entry in
            (entry.offset, entry.element, BraveText.publishedInstant(entry.element.publishedDate) ?? Date.distantPast)
        }
        return dated.sorted { lhs, rhs in
            lhs.date != rhs.date ? lhs.date > rhs.date : lhs.offset < rhs.offset
        }.map { $0.item }
    }

    /// A body without a `results` array (a captive portal's page, say) is an error, not an empty feed.
    private static func parseNewsItems(_ root: JSON?) throws -> [DiscoverItem] {
        guard let results = root?["results"]?.array else { throw SearchError(.server, unreadableMessage) }
        let items: [DiscoverItem] = results.compactMap { result in
            guard result.object != nil, let url = result["url"]?.nonEmptyString,
                  let title = BraveText.clean(result["title"]?.string) else { return nil }
            return DiscoverItem(
                title: title,
                url: url,
                summary: BraveText.clean(result["description"]?.string),
                image: result["thumbnail"]?["src"]?.nonEmptyString,
                favicon: result["meta_url"]?["favicon"]?.nonEmptyString,
                publishedDate: BraveText.isoDate(result["page_age"]?.nonEmptyString)
            )
        }
        return Array(items.prefix(newsResults))
    }

    private static func topicQuery(_ topic: DiscoverTopic) -> String {
        switch topic {
        case .top: return "world news"
        case .tech: return "technology and science news"
        case .business: return "business and finance news"
        case .culture: return "arts, culture and entertainment news"
        case .sports: return "sports news"
        }
    }

    // MARK: Keys

    /// Runs one logical request with the current key. When the API rejects it, asks for the credential
    /// again and retries once, but only when that gives a different key (a new sign-in meanwhile): an
    /// API key cannot be refreshed, so resending the same one would fail the same way.
    private func withKey<T>(_ block: (String) async throws -> T) async throws -> T {
        var key = try await apiKey()
        var retried = false
        while true {
            do {
                return try await block(key)
            } catch BraveSignal.invalidKey {
                if retried { throw Self.unauthorizedFailure }
                let current = try await apiKey(rejected: key)
                if current == key { throw Self.unauthorizedFailure }
                key = current
                retried = true
            }
        }
    }

    /// The Brave key; after a rejection of `rejected`, the key to retry with.
    private func apiKey(rejected: String? = nil) async throws -> String {
        let credential: Credential
        if let rejected {
            credential = try await credentials.credential(rejected: .apiKey(provider: .brave, key: rejected))
        } else {
            credential = try await credentials.credential(for: .brave, forceRefresh: false)
        }
        guard case let .apiKey(.brave, key) = credential else { throw Self.missingKeyFailure }
        return key
    }

    private func isRefused(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return answersRefused.contains(key)
    }

    private func markRefused(_ key: String) {
        lock.lock()
        answersRefused.insert(key)
        lock.unlock()
    }

    // MARK: Requests

    private static func endpoint(_ path: String, query: [(String, String)] = []) -> URL {
        var text = baseURL + path
        if !query.isEmpty {
            text += "?" + query.map { "\(queryEncode($0.0))=\(queryEncode($0.1))" }.joined(separator: "&")
        }
        // Every part is ASCII after encoding, so the URL always parses.
        return URL(string: text)!
    }

    private static let queryAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func queryEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? value
    }

    private static func getRequest(_ url: URL, key: String) -> HTTPRequest {
        HTTPRequest(method: "GET", url: url, headers: [subscriptionHeader: key, "Accept": "application/json"])
    }

    // MARK: Errors

    private enum BraveSignal: Error {
        /// A rejected key that only `withKey` handles.
        case invalidKey
        /// A plan refusal on the Answers endpoint, before any answer text.
        case planRefusal
        /// A 422 on an Answers request that carried `language`.
        case languageRefusal
    }

    private enum ErrorKind {
        case invalidKey, planRefusal, failure(SearchError)
    }

    private struct BraveErrorInfo {
        var status: Int?
        var code: String?
        var detail: String?

        init(status: Int?, code: String?, detail: String?) {
            self.status = status
            self.code = code
            self.detail = detail
        }

        /// Brave's error body: `{"error":{status,code,detail}}`, or the same fields at the top level.
        init(body: String) {
            guard let root = JSON.parse(body), root.object != nil else {
                self.init(status: nil, code: nil, detail: nil)
                return
            }
            if let error = root["error"], error.object != nil {
                self.init(status: Self.int(error["status"]),
                          code: error["code"]?.string ?? root["code"]?.string,
                          detail: error["detail"]?.string ?? root["detail"]?.string)
            } else {
                self.init(status: Self.int(root["status"]), code: root["code"]?.string, detail: root["detail"]?.string)
            }
        }

        static func int(_ value: JSON?) -> Int? {
            if let number = value?.double { return Int(exactly: number) }
            return value?.string.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }

    /// Maps a non-2xx chat response; a plan refusal is signalled so `ask` can fall back to web search.
    private static func chatFailure(_ error: BraveErrorInfo, status: Int, languageSent: Bool) -> Error {
        switch classify(error, httpStatus: status) {
        case .invalidKey: return BraveSignal.invalidKey
        case .planRefusal: return BraveSignal.planRefusal
        case let .failure(failure):
            // Brave also answers 422 for a rejected key and can name a quota in the body: those are not about the field.
            return languageSent && status == 422 && failure.kind == .unknown ? BraveSignal.languageRefusal : failure
        }
    }

    /// Maps a non-2xx search response with the plan-refusal message of its call site.
    private static func httpFailure(_ response: HTTPResponse, planRefusalMessage: String) -> Error {
        switch classify(BraveErrorInfo(body: response.text), httpStatus: response.status) {
        case .invalidKey: return BraveSignal.invalidKey
        case .planRefusal: return SearchError(.unknown, planRefusalMessage)
        case let .failure(failure): return failure
        }
    }

    /// Maps an in-stream error chunk; it never triggers a key retry. A plan refusal falls back to web
    /// search only before any answer text was sent; after that it fails the partial answer.
    private static func streamFailure(_ error: JSON, state: BraveAnswerState) -> Error {
        let info = BraveErrorInfo(status: BraveErrorInfo.int(error["status"]), code: error["code"]?.string, detail: error["detail"]?.string)
        switch classify(info, httpStatus: nil, defaultServer: true) {
        case .invalidKey: return unauthorizedFailure
        case .planRefusal: return state.textSent ? SearchError(.unknown, streamPlanRefusalMessage) : BraveSignal.planRefusal
        case let .failure(failure): return failure
        }
    }

    private static func classify(_ error: BraveErrorInfo, httpStatus: Int?, defaultServer: Bool = false) -> ErrorKind {
        // Brave can return 401 for a plan restriction and 422 for a wrong key: the code decides.
        let status: Int?
        switch error.code?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "SUBSCRIPTION_TOKEN_INVALID": status = 401
        case "OPTION_NOT_IN_PLAN", "RESOURCE_NOT_ALLOWED": status = 403
        case "QUOTA_LIMITED": status = 402
        case "RATE_LIMITED": status = 429
        default: status = error.status ?? httpStatus
        }
        switch status {
        case 401: return .invalidKey
        case 403: return .planRefusal
        case 402: return .failure(SearchError(.outOfCredits, outOfCreditsMessage))
        case 429: return .failure(SearchError(.rateLimited, rateLimitedMessage))
        case let code? where (500...599).contains(code): return .failure(SearchError(.server, serverMessage))
        default:
            if defaultServer { return .failure(SearchError(.server, serverMessage)) }
            return .failure(SearchError(.unknown, unknownMessage(error.detail)))
        }
    }

    private static func unknownMessage(_ detail: String?) -> String {
        let text = BraveText.prefixUTF16(detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", maxErrorDetail)
        return text.isEmpty ? unknownFailureMessage : text
    }

    private static func mapFailure(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        if let failure = error as? SearchError {
            return failure.kind == .network ? networkFailure : failure
        }
        if case BraveSignal.invalidKey? = error as? BraveSignal { return unauthorizedFailure }
        return SearchError(.unknown, unknownFailureMessage)
    }

    private static let unauthorizedFailure = SearchError(.unauthorized, "Your Brave Search API key was rejected. Check it in Settings.")
    private static let missingKeyFailure = SearchError(
        .unauthorized,
        "This request needs a Brave Search API key. Sign in with a Brave Search API key to continue."
    )
    private static let networkFailure = SearchError(.network, "Could not reach Brave Search. Check your connection and try again.")

    // MARK: Queries

    private static func composeQuery(_ request: AskRequest) -> String {
        if request.history.isEmpty { return BraveText.prefixUTF16(request.query, maxQueryLength) }
        let suffix = "\n\nFollow-up question: \(request.query)"
        if suffix.utf16.count >= maxQueryLength { return BraveText.prefixUTF16(request.query, maxQueryLength) }

        let header = "Earlier in this conversation:"
        let budget = maxQueryLength - suffix.utf16.count
        var sections: [String] = []
        var used = header.utf16.count
        for turn in request.history(for: .brave).suffix(maxHistoryTurns).reversed() {
            var section = "Q: " + turn.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = turn.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answer.isEmpty {
                section += "\nA: " + BraveText.prefixUTF16(answer, maxHistoryAnswer)
                if answer.utf16.count > maxHistoryAnswer { section += "…" }
            }
            let cost = section.utf16.count + 2
            if used + cost > budget { break }
            sections.insert(section, at: 0)
            used += cost
        }
        if sections.isEmpty { return BraveText.prefixUTF16(request.query, maxQueryLength) }
        return header + sections.map { "\n\n" + $0 }.joined() + suffix
    }

    private static func searchQuery(_ query: String) -> String {
        BraveText.prefixScalars(BraveText.words(query, limit: maxQueryWords).joined(separator: " "), maxSearchQueryLength)
    }

    /// `q` of the web-search fallback: the question, preceded on a follow-up by the thread's earlier
    /// questions (the last three) that fit Brave's limits, most recent first. Never an answer.
    private static func fallbackQuery(_ request: AskRequest) -> String {
        let question = searchQuery(request.query)
        var words = BraveText.words(question, limit: maxQueryWords).count
        var length = question.unicodeScalars.count
        var earlier: [String] = []
        for turn in request.history.suffix(maxHistoryTurns).reversed() {
            let previous = searchQuery(turn.query)
            let lowered = previous.lowercased()
            if previous.isEmpty || lowered == question.lowercased() || earlier.contains(where: { $0.lowercased() == lowered }) {
                continue
            }
            let previousWords = BraveText.words(previous, limit: maxQueryWords).count
            let previousLength = previous.unicodeScalars.count
            if words + previousWords > maxQueryWords || length + 1 + previousLength > maxSearchQueryLength { break }
            earlier.insert(previous, at: 0)
            words += previousWords
            length += 1 + previousLength
        }
        return (earlier + [question]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: Constants

    private static let baseURL = "https://api.search.brave.com"
    private static let answersPath = "/res/v1/chat/completions"
    private static let webSearchPath = "/res/v1/web/search"
    private static let newsSearchPath = "/res/v1/news/search"
    private static let subscriptionHeader = "X-Subscription-Token"
    private static let model = "brave"
    private static let done = "[DONE]"
    private static let statusSearching = "Searching the web"
    private static let fallbackResults = 10
    private static let newsResults = 20
    private static let freshnessDays = 3
    /// In code points, so an emoji or a rare ideograph counts once and is never cut in half.
    private static let maxSearchQueryLength = 400
    private static let maxQueryWords = 50
    private static let maxSnippet = 300
    private static let maxErrorDetail = 200
    private static let maxQueryLength = 4000
    private static let maxHistoryTurns = 3
    private static let maxHistoryAnswer = 500

    private static let outOfCreditsMessage =
        "Your Brave Search API plan has used up its credits or usage limit. Add credits or raise the limit, then try again."
    private static let rateLimitedMessage = "Brave Search is rate-limiting requests. Try again in a moment."
    private static let serverMessage = "Brave Search had a server error. Try again in a moment."
    private static let unreadableMessage = "Brave Search sent a reply the app couldn't read. Try again."
    private static let unknownFailureMessage = "Something went wrong talking to Brave Search."
    private static let fallbackPlanRefusalMessage =
        "Your Brave Search API key's plan includes neither Answers nor web search. Use a key from a plan that includes them."
    private static let streamPlanRefusalMessage =
        "Brave Search stopped this answer partway: your API key's plan doesn't include it. Try another mode."
    private static let newsPlanRefusalMessage =
        "Your Brave Search API key's plan doesn't include news search, so Discover can't load stories. Use a key from a plan that includes the Search API."
}

/// Mutable state of one streamed answer; used only by the task that reads the stream.
private final class BraveAnswerState {
    var parser = BraveAnswerStreamParser()
    var sources: [Source] = []
    var urlNumbers: [String: Int] = [:]
    var blindspots: [String] = []
    var textSeen = false
    /// Any answer text sent, citation markers included.
    var textSent = false
}
