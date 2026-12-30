import Foundation

/// Exa backend for the API-key route: `POST /answer` (SSE) for answers and `POST /search` for the
/// Discover feed, both against `https://api.exa.ai`.
///
/// Every HTTP request fetches Exa's credential through `CredentialSource.credential(for: .exa, …)`,
/// active or not, so a running answer keeps Exa when the user switches provider; a 401 is retried
/// once only if the credential for the rejected key is a different key.
public final class ExaApiBackend: SearchBackend, Sendable {
    private let transport: HTTPTransport
    private let credentials: CredentialSource
    private let now: @Sendable () -> Date
    private let baseURL: String
    private let relatedTimeout: TimeInterval

    /// `relatedTimeout` bounds the optional follow-up-questions call so it never holds a turn open.
    public init(
        transport: HTTPTransport,
        credentials: CredentialSource,
        now: @escaping @Sendable () -> Date,
        baseURL: String = "https://api.exa.ai",
        relatedTimeout: TimeInterval = 4
    ) {
        self.transport = transport
        self.credentials = credentials
        self.now = now
        self.baseURL = baseURL
        self.relatedTimeout = relatedTimeout
    }

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        answerStream { [self] emit in
            emit(.status(Self.statusSearching))
            do {
                try await streamAnswer(query: composeQuery(request, answerCharacters: Self.maxHistoryAnswer), request: request, emit: emit)
                try await emitRelatedQuestions(request, emit: emit)
            } catch {
                try Task.checkCancellation()
                // Failing after the emitted events lets the consumer keep the text already sent.
                throw mapFailure(error)
            }
        }
    }

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] {
        do {
            let body: JSON = [
                "query": .string(Self.topicQuery(topic)),
                "category": "news",
                "numResults": .number(Double(Self.discoverResults)),
                "startPublishedDate": .string(ExaInstant.format(now().addingTimeInterval(-3 * 24 * 60 * 60))),
                "contents": [
                    "summary": ["query": "Summarize the key news in this article in two sentences."],
                ],
            ]
            let items: [DiscoverItem] = try await withApiKey { key -> [DiscoverItem]? in
                let response = try await self.send(self.post(Self.searchPath, key: key, body: body, accept: Self.acceptJSON))
                if response.status == 401 { return nil }
                guard response.isSuccess else { throw self.httpFailure(status: response.status, body: response.text) }
                return try self.parseSearchResults(response.body)
            }
            // Newest first; undated items last, keeping the server's order among equals.
            return items.enumerated()
                .map { (offset: $0.offset, item: $0.element, instant: ExaInstant.parse($0.element.publishedDate)) }
                .sorted { lhs, rhs in
                    switch (lhs.instant, rhs.instant) {
                    case let (l?, r?) where l != r: return l > r
                    case (.some, .none): return true
                    case (.none, .some): return false
                    default: return lhs.offset < rhs.offset
                    }
                }
                .map(\.item)
        } catch {
            try Task.checkCancellation()
            throw mapFailure(error)
        }
    }

    // MARK: Answer

    private func streamAnswer(query: String, request: AskRequest,
                              emit: @escaping @Sendable (AnswerEvent) -> Void) async throws {
        let body: JSON = [
            "query": .string(query),
            "stream": true,
            "model": .string(Self.model(for: request.mode)),
            "systemPrompt": .string(Self.systemPrompt(request)),
        ]
        var textSeen = false
        try await withApiKey { key -> Void? in
            let response: HTTPStreamResponse
            do {
                response = try await self.transport.stream(self.post(Self.answerPath, key: key, body: body, accept: Self.acceptSSE))
            } catch let error as SearchError where error.kind == .network {
                throw Self.networkFailure
            }
            if response.status == 401 { return nil }
            guard response.isSuccess else {
                throw self.httpFailure(status: response.status, body: (try? await response.collectText()) ?? "")
            }
            do {
                for try await event in response.lines.sseEvents() {
                    // `[DONE]` ends the answer without waiting for the server to close the body.
                    if event.data == "[DONE]" { break }
                    textSeen = try self.handleAnswerPayload(event.data, textSeen: textSeen, emit: emit)
                }
            } catch let error as SearchError where error.kind == .network {
                throw Self.networkFailure
            }
            return ()
        }
        if !textSeen { throw SearchError(.server, "Exa didn't return an answer. Try again.") }
    }

    /// Returns whether answer text has been emitted so far.
    private func handleAnswerPayload(_ payload: String, textSeen: Bool,
                                     emit: (AnswerEvent) -> Void) throws -> Bool {
        if payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return textSeen }
        guard let chunk = JSON.parse(payload), chunk.object != nil else { return textSeen }
        if chunk["tag"]?.string == "ERROR" { throw errorChunkFailure(chunk) }

        var seenText = textSeen
        for choice in chunk["choices"]?.array ?? [] {
            if let content = choice["delta"]?["content"]?.string, !content.isEmpty {
                emit(.textDelta(content))
                seenText = true
            }
        }

        if let citations = chunk["citations"]?.array {
            let sources = citations.compactMap(citationSource)
            emit(.sources(sources))
            if !seenText && !sources.isEmpty {
                emit(.status("Reading \(sources.count) sources"))
            }
        }
        return seenText
    }

    private func emitRelatedQuestions(_ request: AskRequest,
                                      emit: @escaping @Sendable (AnswerEvent) -> Void) async throws {
        let questions: [String]
        do {
            questions = try await withTimeout(relatedTimeout) { try await self.fetchRelatedQuestions(request) } ?? []
        } catch let failure as CredentialFailure {
            // A stale session must stop the turn even if it was noticed during the optional call.
            throw failure
        } catch {
            try Task.checkCancellation()
            // Follow-up questions are a bonus; the answer itself already succeeded.
            return
        }
        let limited = questions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(5)
        if !limited.isEmpty { emit(.related(Array(limited))) }
    }

    private func fetchRelatedQuestions(_ request: AskRequest) async throws -> [String] {
        let language = LanguageDirective.language(request)
        let body: JSON = [
            "query": .string(composeQuery(request, answerCharacters: 0)),
            "systemPrompt": .string(Self.relatedSystemPrompt(request)),
            "model": "exa-fast",
            "outputSchema": [
                "type": "object",
                "description": "Follow-up questions to the query, not an answer to it.",
                "properties": [
                    "questions": [
                        "type": "array",
                        "description": .string("Three short follow-up questions the user is likely to ask next, each written in \(language)."),
                        "items": ["type": "string", "description": .string("One follow-up question, written in \(language).")],
                    ],
                ],
                "required": ["questions"],
            ],
        ]
        return try await withApiKey { key -> [String]? in
            let response = try await self.send(self.post(Self.answerPath, key: key, body: body, accept: Self.acceptJSON))
            if response.status == 401 { return nil }
            guard response.isSuccess else { throw self.httpFailure(status: response.status, body: response.text) }
            return Self.parseRelatedQuestions(response.body)
        }
    }

    /// `work`'s result, or nil when it does not finish within `seconds` (the work is then cancelled).
    private func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                                          _ work: @escaping @Sendable () async throws -> T) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
    }

    // MARK: Requests

    /// Runs one logical API request with the current key; `attempt` returns nil for a 401. On a 401
    /// it asks for the credential again and retries once, but only when that gives a different key
    /// (the user signed in with a new one meanwhile): an API key cannot be refreshed, so resending
    /// the same one would fail the same way.
    private func withApiKey<T>(_ attempt: (String) async throws -> T?) async throws -> T {
        var key = try await apiKey(rejected: nil)
        var retried = false
        while true {
            if let result = try await attempt(key) { return result }
            if retried { throw Self.unauthorizedFailure }
            let current = try await apiKey(rejected: key)
            if current == key { throw Self.unauthorizedFailure }
            key = current
            retried = true
        }
    }

    /// The Exa API key; after a 401 for `rejected`, the key to retry with.
    private func apiKey(rejected: String?) async throws -> String {
        let credential: Credential
        do {
            if let rejected {
                credential = try await credentials.credential(rejected: .apiKey(provider: .exa, key: rejected))
            } else {
                credential = try await credentials.credential(for: .exa, forceRefresh: false)
            }
        } catch let error as SearchError where error.kind == .unauthorized {
            throw CredentialFailure(failure: error)
        }
        if case let .apiKey(.exa, key) = credential { return key }
        throw CredentialFailure(failure: SearchError(
            .unauthorized,
            "This request needs an Exa API key. Sign in with an API key to continue."
        ))
    }

    private func post(_ path: String, key: String, body: JSON, accept: String) -> HTTPRequest {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        return HTTPRequest(
            method: "POST",
            url: URL(string: base + path)!,
            headers: ["x-api-key": key, "Accept": accept, "Content-Type": "application/json"],
            body: body.data()
        )
    }

    private func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            return try await transport.send(request)
        } catch let error as SearchError where error.kind == .network {
            throw Self.networkFailure
        }
    }

    // MARK: Parsing

    private func citationSource(_ citation: JSON) -> Source? {
        guard citation.object != nil, let url = citation["url"]?.nonEmptyString else { return nil }
        let title = citation["title"]?.nonEmptyString ?? url
        let snippet = citation["text"]?.string
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxSnippet)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        return Source(
            url: url,
            title: title,
            favicon: citation["favicon"]?.nonEmptyString,
            image: citation["image"]?.nonEmptyString,
            publishedDate: citation["publishedDate"]?.nonEmptyString,
            author: citation["author"]?.nonEmptyString,
            snippet: snippet
        )
    }

    private func errorChunkFailure(_ chunk: JSON) -> SearchError {
        let error = chunk["payload"]?["error"]
        let code = error?["code"]?.double.flatMap { $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil }
        let message = error?["message"]?.string
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let answerFailure = message.map { "Exa couldn't finish this answer: \(Self.trimTrailingDots($0))." }
        switch code {
        case 401?: return Self.unauthorizedFailure
        case 402?: return SearchError(.outOfCredits, answerFailure ?? Self.outOfCreditsMessage)
        case 429?: return SearchError(.rateLimited, answerFailure ?? Self.rateLimitedMessage)
        case let code? where (500...599).contains(code): return SearchError(.server, answerFailure ?? Self.serverMessage)
        default: return SearchError(.unknown, answerFailure ?? "Exa couldn't finish this answer.")
        }
    }

    private func httpFailure(status: Int, body: String) -> SearchError {
        switch status {
        case 401: return Self.unauthorizedFailure
        case 402: return SearchError(.outOfCredits, Self.outOfCreditsMessage)
        case 429: return SearchError(.rateLimited, Self.rateLimitedMessage)
        case 500...599: return SearchError(.server, Self.serverMessage)
        default: return SearchError(.unknown, Self.parseErrorText(body) ?? Self.unknownMessage)
        }
    }

    private static func parseErrorText(_ body: String) -> String? {
        guard let text = JSON.parse(body)?["error"]?.string else { return nil }
        let capped = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        return capped.isEmpty ? nil : capped
    }

    private static func parseRelatedQuestions(_ body: Data) -> [String] {
        guard let questions = (try? JSON(data: body))?["answer"]?["questions"]?.array else { return [] }
        return questions.compactMap { $0.nonEmptyString }
    }

    /// A body without a `results` array (a captive portal's page, say) is an error, not an empty feed.
    private func parseSearchResults(_ body: Data) throws -> [DiscoverItem] {
        guard let results = (try? JSON(data: body))?["results"]?.array else {
            throw SearchError(.server, Self.unreadableMessage)
        }
        return results.compactMap { result in
            guard result.object != nil,
                  let title = result["title"]?.nonEmptyString,
                  let url = result["url"]?.nonEmptyString else { return nil }
            return DiscoverItem(
                title: title,
                url: url,
                summary: result["summary"]?.nonEmptyString,
                image: result["image"]?.nonEmptyString,
                favicon: result["favicon"]?.nonEmptyString,
                publishedDate: result["publishedDate"]?.nonEmptyString
            )
        }
    }

    // MARK: Prompts

    private static let contextHeader = "\n\nEarlier in this conversation, for context (oldest first):"

    /// `query` is Exa's retrieval query as well as the question, and its sources come back in the
    /// language of the query's words. A follow-up therefore opens with the latest question and
    /// replays at most three earlier turns after it, and no instruction is added: those go in
    /// `systemPrompt`. `answerCharacters` is how much of each earlier answer is replayed; 0 replays
    /// the questions alone.
    private func composeQuery(_ request: AskRequest, answerCharacters: Int) -> String {
        let question = String(request.query.prefix(Self.maxQueryLength))
        if request.history.isEmpty { return question }

        var budget = Self.maxQueryLength - question.count - Self.contextHeader.count
        var sections: [String] = []
        for turn in request.history(for: .exa).suffix(3).reversed() {
            var section = "Q: " + turn.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = HistoryCitations.strip(turn.answer, sourceCount: turn.sources.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if answerCharacters > 0, !answer.isEmpty {
                section += "\nA: " + answer.prefix(answerCharacters)
                if answer.count > answerCharacters { section += "…" }
            }
            let cost = section.count + 2
            if cost > budget { break }
            sections.insert(section, at: 0)
            budget -= cost
        }
        if sections.isEmpty { return question }
        return question + Self.contextHeader + sections.map { "\n\n" + $0 }.joined()
    }

    static func systemPrompt(_ request: AskRequest) -> String {
        // Exa adds this prompt to instructions of its own, so the language is named first as well as last.
        let opening = LanguageDirective.lead(request)
            ?? "Answer language: \(LanguageDirective.language(request)), with the exceptions in the language rule at the end."
        let base = "Answer in clear Markdown. Lead with the direct answer, then add brief supporting detail. "
            + "Use short paragraphs; use headings and lists only when they make the answer easier to scan."
        let preference: String?
        switch request.focus {
        case .web: preference = nil
        case .academic: preference = "Prefer peer-reviewed papers and scholarly sources."
        case .news: preference = "Prefer recent reporting from established news outlets."
        case .social: preference = "Prefer discussions on Reddit, X, Hacker News and forums."
        case .code: preference = "Prefer official documentation, GitHub and Stack Overflow."
        }
        // The language rule goes last so it outweighs the English instructions above.
        return [opening, base, queryLayout(request), preference, LanguageDirective.answer(request)]
            .compactMap { $0 }.joined(separator: " ")
    }

    /// The task and its language stay out of `query`, which Exa also searches with.
    static func relatedSystemPrompt(_ request: AskRequest) -> String {
        [
            "Do not answer the query. Suggest three short follow-up questions the user is likely to ask next.",
            queryLayout(request),
            LanguageDirective.related(request),
        ].compactMap { $0 }.joined(separator: " ")
    }

    /// Tells Exa which part of a follow-up's `query` is the question, since the query itself carries no instruction.
    private static func queryLayout(_ request: AskRequest) -> String? {
        request.history.isEmpty
            ? nil : "The query opens with the user's latest question; any earlier conversation after it is context only."
    }

    static func model(for mode: SearchMode) -> String {
        switch mode {
        case .fast: return "exa-fast"
        case .search: return "exa"
        case .pro: return "exa-pro"
        case .research: return "exa-research"
        }
    }

    static func topicQuery(_ topic: DiscoverTopic) -> String {
        switch topic {
        case .top: return "The biggest news stories from around the world today"
        case .tech: return "The latest technology and science news today"
        case .business: return "The latest business, markets and finance news today"
        case .culture: return "The latest arts, culture and entertainment news today"
        case .sports: return "The latest sports news and results today"
        }
    }

    // MARK: Failures

    private func mapFailure(_ error: Error) -> Error {
        switch error {
        case is CancellationError: return error
        case let failure as CredentialFailure: return failure.failure
        case let failure as SearchError: return failure
        default: return SearchError(.unknown, Self.unknownMessage)
        }
    }

    private static func trimTrailingDots(_ text: String) -> String {
        var out = Substring(text)
        while out.hasSuffix(".") { out = out.dropLast() }
        return String(out)
    }

    private static let unauthorizedFailure = SearchError(.unauthorized, "Your Exa API key was rejected. Check it in Settings.")
    private static let networkFailure = SearchError(.network, "Could not reach Exa. Check your connection and try again.")

    private static let answerPath = "/answer"
    private static let searchPath = "/search"
    private static let acceptJSON = "application/json"
    private static let acceptSSE = "text/event-stream"
    private static let statusSearching = "Searching the web"
    private static let discoverResults = 20
    private static let maxQueryLength = 4000
    private static let maxHistoryAnswer = 500
    private static let maxSnippet = 300
    private static let outOfCreditsMessage = "Your Exa account is out of credits. Add credits and try again."
    private static let rateLimitedMessage = "Exa is rate-limiting requests. Try again in a moment."
    private static let serverMessage = "Exa had a server error. Try again in a moment."
    private static let unreadableMessage = "Exa sent a reply the app couldn't read. Try again."
    private static let unknownMessage = "Something went wrong talking to Exa."
}

/// A credential problem (signed out, or a non-Exa-key credential) that must end the turn even when
/// it surfaces during the optional follow-up-questions call.
private struct CredentialFailure: Error {
    let failure: SearchError
}
