import Foundation

/// Parallel backend for the API-key and OAuth routes: `POST /v1/responses` (SSE) for answers and
/// `POST /v1/search` for the Discover feed, both against `https://api.parallel.ai`.
///
/// Parallel returns an OAuth access token that is itself an API key, so both credential shapes use
/// the `x-api-key` header. Every request fetches Parallel's credential whether or not it is active,
/// so a running answer keeps Parallel when the user switches provider; a 401 is retried once only if
/// `credential(rejected:)` gives a different credential (a refreshed OAuth token); an API key cannot
/// be refreshed, so the rejected request is not resent.
public final class ParallelBackend: SearchBackend, @unchecked Sendable {
    private let transport: HTTPTransport
    private let credentials: CredentialSource
    private let now: @Sendable () -> Date
    private let baseURL: String
    /// How long a finished answer waits for its follow-up questions.
    let relatedTimeoutNanoseconds: UInt64

    public convenience init(transport: HTTPTransport, credentials: CredentialSource, now: @escaping @Sendable () -> Date) {
        self.init(transport: transport, credentials: credentials, now: now, baseURL: "https://api.parallel.ai")
    }

    init(transport: HTTPTransport, credentials: CredentialSource, now: @escaping @Sendable () -> Date,
         baseURL: String, relatedTimeoutNanoseconds: UInt64 = 4_000_000_000) {
        self.transport = transport
        self.credentials = credentials
        self.now = now
        self.baseURL = baseURL
        self.relatedTimeoutNanoseconds = relatedTimeoutNanoseconds
    }

    // MARK: Ask

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        answerStream { [self] emit in
            emit(.status(Self.statusSearching))
            let related = RelatedSlot()
            defer { related.cancel() }
            do {
                try await streamAnswer(request, emit: emit, related: related)
                guard let task = related.task else { return }
                guard let questions = try await awaitRelated(task) else { return }
                let trimmed = questions
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(Self.maxRelated)
                if !trimmed.isEmpty { emit(.related(Array(trimmed))) }
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                throw mapFailure(error)
            }
        }
    }

    private func streamAnswer(_ request: AskRequest, emit: @escaping @Sendable (AnswerEvent) -> Void,
                              related: RelatedSlot) async throws {
        let body = answerBody(request)
        try await withCredential { [self] secret in
            let response = try await openStream(Self.responsesPath, secret: secret, body: body)
            if related.task == nil, response.status == 200 {
                // Starts once the answer stream is accepted so the low-effort call runs alongside the
                // research instead of after it.
                related.start(Task { try await self.fetchRelatedQuestions(request) })
            }
            let state = AnswerState()
            for try await event in response.lines.sseEvents() {
                let payload = event.data
                if payload == "[DONE]" { break }
                try handleAnswerPayload(payload, state: state, emit: emit)
            }
            try flushAnswer(state, emit: emit)
        }
    }

    /// The follow-up questions, or nil when they did not arrive in time.
    private func awaitRelated(_ task: Task<[String], Error>) async throws -> [String]? {
        let timeout = relatedTimeoutNanoseconds
        return try await withThrowingTaskGroup(of: [String]?.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(nanoseconds: timeout)
                return nil
            }
            defer {
                task.cancel()
                group.cancelAll()
            }
            return try await group.next() ?? nil
        }
    }

    private func fetchRelatedQuestions(_ request: AskRequest) async throws -> [String] {
        let language = LanguageDirective.language(request)
        let body: JSON = [
            "model": .string(Self.model),
            "reasoning": ["effort": "low"],
            // The question travels alone: English scaffolding in the same message outweighs a short question's language.
            "instructions": .string(Self.relatedInstructions + " " + LanguageDirective.related(request)),
            "input": .string(request.query),
            "text": [
                "format": [
                    "type": "json_schema",
                    "name": "follow_up_questions",
                    "schema": [
                        "type": "object",
                        "properties": [
                            "questions": [
                                "type": "array",
                                "description": .string("3 short follow-up questions, each written in \(language)."),
                                "items": [
                                    "type": "string",
                                    "description": .string("One follow-up question written in \(language)."),
                                ],
                            ],
                        ],
                        "required": ["questions"],
                        "additionalProperties": false,
                    ],
                ],
            ],
        ]
        do {
            let response = try await withCredential { [self] secret in
                try await sendJSON(Self.responsesPath, secret: secret, body: body.data())
            }
            return parseRelatedQuestions(response.body)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            // A signed-out session invalidates the ask. An HTTP failure from the bonus call does not.
            if let searchError = error as? SearchError, searchError.kind == .unauthorized { throw searchError }
            return []
        }
    }

    // MARK: Discover

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] {
        do {
            let body: JSON = [
                "objective": .string("\(Self.topicSentence(topic)). Only news articles published in the last three days."),
                "search_queries": .array(Self.searchQueries(topic).map { .string($0) }),
                "advanced_settings": [
                    "max_results": .number(Double(Self.discoverResults)),
                    "source_policy": ["after_date": .string(Self.afterDate(now()))],
                ],
            ]
            let response = try await withCredential { [self] secret in
                try await sendJSON(Self.searchPath, secret: secret, body: body.data())
            }
            let items = try parseSearchResults(response.body)
            return items.enumerated().sorted { lhs, rhs in
                let l = Self.publishedInstant(lhs.element.publishedDate) ?? .distantPast
                let r = Self.publishedInstant(rhs.element.publishedDate) ?? .distantPast
                return l != r ? l > r : lhs.offset < rhs.offset
            }.map(\.element)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw mapFailure(error)
        }
    }

    /// UTC calendar date three days before `date`, as `yyyy-MM-dd`.
    static func afterDate(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day = calendar.date(byAdding: .day, value: -3, to: date) ?? date
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        func pad(_ value: Int?, _ width: Int) -> String {
            let digits = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(pad(c.year, 4))-\(pad(c.month, 2))-\(pad(c.day, 2))"
    }

    // MARK: Request bodies

    private func answerBody(_ request: AskRequest) -> Data {
        let instructionText = Self.instructions(request)
        var body: [String: JSON] = [
            "model": .string(Self.model),
            "input": input(for: request, instructions: instructionText),
            "instructions": .string(instructionText),
            "reasoning": ["effort": .string(Self.effort(request.mode))],
            "stream": true,
        ]
        if let domains = Self.allowedDomains(request.focus) {
            body["tools"] = [
                [
                    "type": "web_search",
                    "filters": ["allowed_domains": .array(domains.map { .string($0) })],
                ],
            ]
        }
        return JSON.object(body).data()
    }

    /// The Responses API has no language field, so the final user message ends with the language,
    /// after any replayed answers that may be in another one.
    private func input(for request: AskRequest, instructions: String) -> JSON {
        let query = String(request.query.prefix(Self.maxQueryLength)) + "\n\n" + LanguageDirective.reminder(request)
        if request.history.isEmpty { return .string(query) }

        var turns: [[(role: String, content: String)]] = request.history(for: .parallel)
            .suffix(Self.maxHistoryTurns)
            .map { turn in
                var messages = [(role: "user", content: turn.query.trimmingCharacters(in: .whitespacesAndNewlines))]
                let answer = Self.historyAnswer(turn.answer, sourceCount: turn.sources.count)
                if !answer.isEmpty { messages.append((role: "assistant", content: answer)) }
                return messages
            }
        func contentLength() -> Int { turns.reduce(0) { $0 + $1.reduce(0) { $0 + $1.content.count } } }
        while !turns.isEmpty, contentLength() + query.count + instructions.count > Self.maxRequestLength {
            turns.removeFirst()
        }

        var messages: [JSON] = turns.flatMap { $0 }.map { ["role": .string($0.role), "content": .string($0.content)] }
        messages.append(["role": "user", "content": .string(query)])
        return .array(messages)
    }

    private static func historyAnswer(_ answer: String, sourceCount: Int) -> String {
        let trimmed = HistoryCitations.strip(answer, sourceCount: sourceCount).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxHistoryAnswer ? String(trimmed.prefix(maxHistoryAnswer)) + "…" : trimmed
    }

    static func instructions(_ request: AskRequest) -> String {
        // Parallel prepends the instructions to the request, so the language is named before the
        // English scaffolding and again after it.
        var text = LanguageDirective.lead(request)
            ?? "Write the entire answer in \(LanguageDirective.language(request)) unless the user's latest question explicitly asks for another language."
        text += " " + baseInstructions
        if request.mode == .research { text += " " + researchInstructions }
        if let hint = focusHint(request.focus) { text += " " + hint }
        return text + " " + LanguageDirective.answer(request)
    }

    private static func focusHint(_ focus: Focus) -> String? {
        switch focus {
        case .web: return nil
        case .academic: return "Prefer peer-reviewed papers and scholarly sources."
        case .news: return "Prefer recent reporting from established news outlets."
        case .social: return "Prefer discussions on Reddit, X, Hacker News and forums."
        case .code: return "Prefer official documentation, GitHub and Stack Overflow."
        }
    }

    private static func effort(_ mode: SearchMode) -> String {
        switch mode {
        case .fast: return "low"
        case .search: return "medium"
        case .pro, .research: return "high"
        }
    }

    static func allowedDomains(_ focus: Focus) -> [String]? {
        switch focus {
        case .academic: return academicDomains
        case .social: return socialDomains
        case .web, .news, .code: return nil
        }
    }

    // MARK: Answer events

    private func handleAnswerPayload(_ payload: String, state: AnswerState,
                                     emit: @Sendable (AnswerEvent) -> Void) throws {
        if payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        guard let event = JSON.parse(payload), event.object != nil else { return }

        switch event["type"]?.string {
        case "response.output_item.added":
            guard let item = event["item"], item.object != nil else { return }
            if item["type"]?.string == "message" {
                if !state.textStarted {
                    state.textStarted = true
                    emit(.status(Self.statusWriting))
                }
            } else {
                handleWebAction(item, state: state, emit: emit)
            }

        case "response.output_item.done":
            guard let item = event["item"], item.object != nil else { return }
            handleWebAction(item, state: state, emit: emit)

        case "response.output_text.delta":
            guard let delta = event["delta"]?.string else { return }
            state.text.append(contentsOf: delta.unicodeScalars)

        case "response.output_text.annotation.added":
            guard let annotation = event["annotation"], annotation.object != nil else { return }
            Self.addCitation(annotation, to: &state.citations, partOffset: state.emittedLength)

        case "response.output_text.done":
            if state.text.count == state.emittedLength {
                state.text.append(contentsOf: (event["text"]?.string ?? "").unicodeScalars)
            }
            if !state.text.isEmpty { try flushAnswer(state, emit: emit) }

        case "response.completed", "response.incomplete":
            extractCompletedOutput(event["response"], state: state)
            if event["type"]?.string == "response.incomplete" {
                if !state.text.isEmpty { try flushAnswer(state, emit: emit) }
                throw SearchError(.server, "Parallel returned an incomplete answer. Try again.")
            }
            try flushAnswer(state, emit: emit)

        case "response.failed":
            let error = event["response"]?["error"]
            throw Self.streamFailure(code: Self.primitiveText(error?["code"]), message: Self.nonBlank(error?["message"]))

        case "error":
            let nested = event["error"]
            throw Self.streamFailure(
                code: Self.primitiveText(event["code"]) ?? Self.primitiveText(nested?["code"]),
                message: Self.nonBlank(event["message"]) ?? Self.nonBlank(nested?["message"])
            )

        default:
            break
        }
    }

    /// Research progress; once the answer is being written, actions reported late only extend the source list.
    private func handleWebAction(_ item: JSON, state: AnswerState, emit: @Sendable (AnswerEvent) -> Void) {
        guard item["type"]?.string == "web_search_call", let action = item["action"], action.object != nil else { return }
        if let id = item["id"]?.string, !state.seenActions.insert(id).inserted { return }

        switch action["type"]?.string {
        case "search":
            guard let query = Self.firstQuery(action) ?? Self.nonBlank(action["query"]) else { return }
            if !state.textStarted { emit(.status("Searching for “\(query)”")) }
        case "open_page":
            guard let url = Self.nonBlank(action["url"]) else { return }
            if state.readPageURLs.insert(url).inserted {
                state.readPages.append(ParallelCitations.pageSource(url))
            }
            emit(.sources(state.readPages))
            state.sourcesSent = true
            if !state.textStarted { emit(.status(Self.readingStatus(state.readPages.count))) }
        default:
            break
        }
    }

    private static func firstQuery(_ action: JSON) -> String? {
        guard let first = action["queries"]?[0]?.string else { return nil }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func addCitation(_ annotation: JSON, to citations: inout [ParallelUrlCitation], partOffset: Int) {
        guard annotation["type"]?.string == "url_citation",
              let url = nonBlank(annotation["url"]),
              let start = integer(annotation["start_index"]),
              let end = integer(annotation["end_index"]) else { return }
        citations.append(ParallelUrlCitation(url: url, title: nonBlank(annotation["title"]),
                                             startIndex: partOffset.addingClamped(start),
                                             endIndex: partOffset.addingClamped(end)))
    }

    private func extractCompletedOutput(_ response: JSON?, state: AnswerState) {
        guard let output = response?["output"]?.array else { return }
        var finalText: [Unicode.Scalar] = []
        var finalCitations: [ParallelUrlCitation] = []
        for item in output where item["type"]?.string == "message" {
            guard let content = item["content"]?.array else { continue }
            for part in content where part["type"]?.string == "output_text" {
                guard let text = part["text"]?.string else { continue }
                let partOffset = finalText.count
                finalText.append(contentsOf: text.unicodeScalars)
                for annotation in part["annotations"]?.array ?? [] where annotation.object != nil {
                    Self.addCitation(annotation, to: &finalCitations, partOffset: partOffset)
                }
            }
        }
        // A final snapshot repeats streamed parts. Never replace text already delivered to the consumer.
        let emitted = state.emittedLength
        guard finalText.count >= state.text.count,
              finalText[0..<emitted].elementsEqual(state.text[0..<emitted]) else { return }
        state.text.removeSubrange(emitted...)
        state.text.append(contentsOf: finalText[emitted...])
        state.citations += finalCitations.filter { emitted == 0 || $0.endIndex > emitted }
    }

    private func flushAnswer(_ state: AnswerState, emit: @Sendable (AnswerEvent) -> Void) throws {
        if state.emittedLength != 0, state.emittedLength == state.text.count { return }
        let cited = ParallelCitations.apply(text: Self.string(state.text[...]), citations: state.citations,
                                            readPages: state.readPages)
        if !cited.sources.isEmpty || state.sourcesSent, cited.sources != state.emittedSources {
            emit(.sources(cited.sources))
        }
        if cited.text.isEmpty {
            throw SearchError(.server, "Parallel didn't return an answer. Try again.")
        }
        // textDelta is append-only. A marker at a word boundary may move when later text arrives; if the
        // rendered prefix changed, keep it and append the new raw text rather than repeating it.
        let citedScalars = Array(cited.text.unicodeScalars)
        let delta: ArraySlice<Unicode.Scalar> = citedScalars.starts(with: state.emittedText)
            ? citedScalars[state.emittedText.count...]
            : state.text[state.emittedLength...]
        emit(.textDelta(Self.string(delta)))
        state.emittedLength = state.text.count
        state.emittedText.append(contentsOf: delta)
        state.emittedSources = cited.sources
    }

    private static func readingStatus(_ count: Int) -> String {
        count == 1 ? "Reading 1 source" : "Reading \(count) sources"
    }

    // MARK: Requests

    /// Runs one logical API request with Parallel's credential. On a 401 it asks for the credential
    /// again and retries once, but only when that gives a different one (a refreshed OAuth token, or a
    /// new sign-in meanwhile): resending the same API key would fail the same way.
    private func withCredential<T>(_ attempt: (String) async throws -> T) async throws -> T {
        var credential = try await parallelCredential(rejected: nil)
        var retried = false
        while true {
            do {
                return try await attempt(credential.secret)
            } catch is UnauthorizedSignal {
                if retried { throw UnauthorizedSignal() }
                let current = try await parallelCredential(rejected: credential)
                if current == credential { throw UnauthorizedSignal() }
                credential = current
                retried = true
            } catch let error as SearchError where error.kind == .network {
                throw Self.networkFailure()
            }
        }
    }

    /// Parallel's credential; after a 401 for `rejected`, the one to retry with.
    private func parallelCredential(rejected: Credential?) async throws -> Credential {
        let credential: Credential
        if let rejected {
            credential = try await credentials.credential(rejected: rejected)
        } else {
            credential = try await credentials.credential(for: .parallel, forceRefresh: false)
        }
        guard credential.provider == .parallel else {
            throw SearchError(.unauthorized, "Sign in to Parallel to continue.")
        }
        return credential
    }

    private func postRequest(_ path: String, secret: String, body: Data, accept: String) -> HTTPRequest {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        return HTTPRequest(
            method: "POST",
            url: URL(string: base + path)!,
            headers: ["x-api-key": secret, "Accept": accept, "Content-Type": "application/json; charset=utf-8"],
            body: body
        )
    }

    private func sendJSON(_ path: String, secret: String, body: Data) async throws -> HTTPResponse {
        let response = try await transport.send(postRequest(path, secret: secret, body: body, accept: Self.acceptJSON))
        if response.status == 401 { throw UnauthorizedSignal() }
        guard response.isSuccess else { throw Self.httpFailure(status: response.status, body: response.text) }
        return response
    }

    private func openStream(_ path: String, secret: String, body: Data) async throws -> HTTPStreamResponse {
        let response = try await transport.stream(postRequest(path, secret: secret, body: body, accept: Self.acceptSSE))
        if response.status == 401 { throw UnauthorizedSignal() }
        guard response.isSuccess else {
            let text = (try? await response.collectText()) ?? ""
            throw Self.httpFailure(status: response.status, body: text)
        }
        return response
    }

    // MARK: Errors

    static func streamFailure(code: String?, message: String?) -> SearchError {
        let normalized = code?.lowercased()
        let serverMessage = message.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxErrorLength)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        func contains(_ term: String) -> Bool { normalized?.contains(term) == true }
        if normalized == "429" || contains("rate_limit") { return rateLimitedFailure() }
        if normalized == "402" || contains("insufficient") || contains("credit") || contains("quota") || contains("payment") {
            return outOfCreditsFailure()
        }
        if normalized == "401" || contains("invalid_api_key") { return unauthorizedFailure() }
        return SearchError(.server, serverMessage.map { "Parallel could not finish this answer: \($0)" } ?? serverErrorMessage)
    }

    static func httpFailure(status: Int, body: String) -> SearchError {
        switch status {
        case 401: return unauthorizedFailure()
        case 402: return outOfCreditsFailure()
        case 429: return rateLimitedFailure()
        case 408, 500...599: return SearchError(.server, serverErrorMessage)
        default:
            return SearchError(.unknown, parseErrorMessage(body).map { "Parallel rejected the request: \($0)" } ?? unknownMessage)
        }
    }

    private static func parseErrorMessage(_ body: String) -> String? {
        guard let root = JSON.parse(body), root.object != nil else { return nil }
        let message = nonBlank(root["error"]?["message"]) ?? nonBlank(root["message"]) ?? nonBlank(root["error"])
        return message.map { String($0.prefix(maxErrorLength)) }
    }

    private func mapFailure(_ error: Error) -> Error {
        switch error {
        case is UnauthorizedSignal: return Self.unauthorizedFailure()
        case let error as SearchError: return error
        default: return SearchError(.unknown, Self.unknownMessage)
        }
    }

    private static func unauthorizedFailure() -> SearchError {
        SearchError(.unauthorized, "Parallel rejected your API key. Sign in again to continue.")
    }

    private static func outOfCreditsFailure() -> SearchError { SearchError(.outOfCredits, outOfCreditsMessage) }
    private static func rateLimitedFailure() -> SearchError { SearchError(.rateLimited, rateLimitedMessage) }

    private static func networkFailure() -> SearchError {
        SearchError(.network, "Could not reach Parallel. Check your connection and try again.")
    }

    /// HTTP 401, distinct from a local credential lookup failure until the public backend boundary.
    private struct UnauthorizedSignal: Error {}

    // MARK: Responses

    private func parseRelatedQuestions(_ body: Data) -> [String] {
        guard let root = try? JSON(data: body), root.object != nil,
              let raw = Self.nonBlank(root["output_text"]) ?? Self.messageOutputText(root),
              let payload = JSON.parse(raw),
              let questions = payload["questions"]?.array else { return [] }
        return questions.compactMap(\.string)
    }

    private static func messageOutputText(_ root: JSON) -> String? {
        guard let output = root["output"]?.array else { return nil }
        var text = ""
        for item in output where item["type"]?.string == "message" {
            for part in item["content"]?.array ?? [] where part["type"]?.string == "output_text" {
                text += part["text"]?.string ?? ""
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// A body without a `results` array (a captive portal's page, say) is an error, not an empty feed.
    private func parseSearchResults(_ body: Data) throws -> [DiscoverItem] {
        guard let root = try? JSON(data: body), let results = root["results"]?.array else {
            throw SearchError(.server, Self.unreadableMessage)
        }
        return results.compactMap { result in
            guard let title = Self.nonBlank(result["title"]), let url = Self.nonBlank(result["url"]) else { return nil }
            return DiscoverItem(
                title: title,
                url: url,
                summary: Self.excerptSummary(result["excerpts"]?.array, title: title),
                publishedDate: Self.nonBlank(result["publish_date"])
            )
        }
    }

    private static func excerptSummary(_ excerpts: [JSON]?, title: String) -> String? {
        for excerpt in excerpts ?? [] {
            guard let text = excerpt.string else { continue }
            let cleaned = cleanExcerpt(text, title: title)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    private static func cleanExcerpt(_ excerpt: String, title: String) -> String {
        var lines = excerpt.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Section Title:") && $0 != "Content:" }
            .map { $0.replacingOccurrences(of: "... (content truncated)", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .map(dropHeadingMarker)
            .filter { !$0.isEmpty }
        if lines.first == title.trimmingCharacters(in: .whitespacesAndNewlines) { lines.removeFirst() }
        let text = lines.joined(separator: "\n")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return truncateSummary(text)
    }

    /// Drops a leading Markdown heading marker (`^#{1,6}\s*`).
    private static func dropHeadingMarker(_ line: String) -> String {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard hashes > 0 else { return line }
        return String(line.dropFirst(min(hashes, 6)).drop(while: { $0.isWhitespace }))
    }

    private static func truncateSummary(_ text: String) -> String {
        let chars = Array(text)
        guard chars.count > maxSummaryLength else { return text }
        let boundary = chars[0...maxSummaryLength].lastIndex(of: " ") ?? 0
        let end = boundary > 0 ? boundary : maxSummaryLength
        var cut = String(chars[0..<end])
        while cut.last?.isWhitespace == true { cut.removeLast() }
        return cut + "…"
    }

    private static func topicSentence(_ topic: DiscoverTopic) -> String {
        switch topic {
        case .top: return "The biggest news stories from around the world today"
        case .tech: return "The latest technology and science news today"
        case .business: return "The latest business, markets and finance news today"
        case .culture: return "The latest arts, culture and entertainment news today"
        case .sports: return "The latest sports news and results today"
        }
    }

    private static func searchQueries(_ topic: DiscoverTopic) -> [String] {
        switch topic {
        case .top: return ["world news today", "breaking news"]
        case .tech: return ["technology news", "science news"]
        case .business: return ["business news", "markets finance news"]
        case .culture: return ["arts culture news", "entertainment news"]
        case .sports: return ["sports news", "sports results"]
        }
    }

    /// An ISO-8601 instant, offset date-time or plain date (midnight UTC); nil when unreadable.
    static func publishedInstant(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(identifier: "UTC")
        if value.count == 10, let date = formatter.date(from: value) { return date }
        return nil
    }

    // MARK: JSON helpers

    private static func nonBlank(_ value: JSON?) -> String? { value?.nonEmptyString }

    /// A primitive's text (numbers without a fraction as integers); nil for null, objects and arrays.
    private static func primitiveText(_ value: JSON?) -> String? {
        switch value {
        case let .string(s)?: return s
        case let .bool(b)?: return b ? "true" : "false"
        case let .number(d)?:
            if d.rounded() == d, abs(d) < 1e15 { return String(Int64(d)) }
            return String(d)
        default: return nil
        }
    }

    private static func integer(_ value: JSON?) -> Int? {
        guard let d = value?.double, d.rounded() == d, abs(d) <= Double(Int32.max) + 1 else { return nil }
        return Int(d)
    }

    private static func string<S: Sequence>(_ scalars: S) -> String where S.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    // MARK: State

    /// Streaming state of one answer; text and offsets are in Unicode scalars (code points).
    private final class AnswerState {
        var text: [Unicode.Scalar] = []
        var citations: [ParallelUrlCitation] = []
        var readPages: [Source] = []
        var readPageURLs: Set<String> = []
        var seenActions: Set<String> = []
        var sourcesSent = false
        var textStarted = false
        var emittedLength = 0
        var emittedText: [Unicode.Scalar] = []
        var emittedSources: [Source]?
    }

    /// The follow-up questions task of one ask, cancelled when the ask ends.
    private final class RelatedSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Task<[String], Error>?

        var task: Task<[String], Error>? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func start(_ task: Task<[String], Error>) {
            lock.lock()
            stored = task
            lock.unlock()
        }

        func cancel() { task?.cancel() }
    }

    // MARK: Constants

    private static let responsesPath = "/v1/responses"
    private static let searchPath = "/v1/search"
    private static let model = "parallel"
    private static let acceptJSON = "application/json"
    private static let acceptSSE = "text/event-stream"
    private static let statusSearching = "Searching the web"
    private static let statusWriting = "Writing the answer"
    private static let discoverResults = 20
    private static let maxQueryLength = 4000
    private static let maxHistoryTurns = 3
    private static let maxHistoryAnswer = 1500
    private static let maxRequestLength = 20000
    private static let maxSummaryLength = 300
    private static let maxRelated = 5
    private static let maxErrorLength = 200

    static let baseInstructions =
        "Answer in clear Markdown. Lead with the direct answer, then add brief supporting detail. " +
        "Use short paragraphs; use headings and lists only when they make the answer easier to scan. " +
        "Do not write citation markers or a list of sources; citations are attached separately."
    static let relatedInstructions =
        "Suggest 3 short follow-up questions a curious reader might ask next about the user's question. Do not answer the question."
    static let researchInstructions =
        "Write an in-depth report: open with a short summary, then cover the topic in sections with " +
        "headings, compare viewpoints and note open questions."

    static let outOfCreditsMessage =
        "Your Parallel account is out of credits. Add credits at platform.parallel.ai and try again."
    static let rateLimitedMessage = "Parallel is rate-limiting requests. Try again in a moment."
    static let serverErrorMessage = "Parallel had a server error. Try again in a moment."
    static let unreadableMessage = "Parallel sent a reply the app couldn't read. Try again."
    static let unknownMessage = "Something went wrong talking to Parallel."

    static let academicDomains = [
        "arxiv.org", "biorxiv.org", "medrxiv.org", "ncbi.nlm.nih.gov", "nature.com", "science.org",
        "sciencedirect.com", "springer.com", "wiley.com", "plos.org", "cell.com", "thelancet.com",
        "nejm.org", "jamanetwork.com", "bmj.com", "pnas.org", "acm.org", "ieee.org",
        "semanticscholar.org", "jstor.org", "ssrn.com", "openreview.net", "aclanthology.org", ".edu",
    ]
    static let socialDomains = [
        "reddit.com", "news.ycombinator.com", "x.com", "twitter.com", "bsky.app", "threads.net",
        "mastodon.social", "stackexchange.com", "quora.com", "lobste.rs", "youtube.com",
    ]
}

private extension Int {
    func addingClamped(_ other: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : sum
    }
}
