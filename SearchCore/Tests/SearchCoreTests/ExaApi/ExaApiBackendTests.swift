import Foundation
import XCTest
@testable import SearchCore

final class ExaApiBackendTests: XCTestCase {
    private let searching = AnswerEvent.status("Searching the web")

    // MARK: Answer stream

    func testStreamsCitationsTextAndIgnoresCostInOrderUntilDone() async throws {
        let transport = FakeTransport(responses: [sse(try fixture("ExaApi/answer-stream.sse")), httpError(500)])
        let events = try await collect(backend(transport).ask(askRequest()))

        XCTAssertEqual(events.count, 5)
        XCTAssertEqual(events[0], searching)
        guard case let .sources(sources) = events[1] else { return XCTFail("expected sources, got \(events[1])") }
        XCTAssertEqual(sources.map(\.url), ["https://exa.ai", "https://docs.exa.ai"])
        XCTAssertEqual(sources[0], Source(url: "https://exa.ai", title: "Exa", favicon: "https://exa.ai/favicon.ico",
                                          publishedDate: "2026-11-20T00:00:00.000Z", author: "Exa",
                                          snippet: "A search engine for AI."))
        XCTAssertEqual(sources[1].snippet?.count, 300)
        XCTAssertEqual(events[2], .status("Reading 2 sources"))
        // Text after `[DONE]` is never read.
        XCTAssertEqual(Array(events[3...]), [.textDelta("Exa is "), .textDelta("great.")])
    }

    func testFixtureServerStreamKeepsTextAndMapsCitationsAfterIt() async throws {
        let transport = FakeTransport(responses: [sse(try fixture("ExaApi/answer-stream-server.sse")), httpError(500)])
        let events = try await collect(backend(transport).ask(askRequest()))

        XCTAssertEqual(answerText(events), "# Small modular reactors\n\nUtilities placed the first fleet orders this month.")
        // Citations after the text bring no "Reading" status.
        XCTAssertFalse(events.contains { if case let .status(s) = $0 { return s.hasPrefix("Reading") }; return false })
        let sources = lastSources(events)
        XCTAssertEqual(sources.count, 2, "a citation without a URL is dropped")
        XCTAssertEqual(sources[0].image, "https://picsum.photos/seed/smr-1/800/450")
        XCTAssertEqual(sources[0].author, "World Nuclear Association")
        XCTAssertNil(sources[0].snippet)
        XCTAssertEqual(sources[1].title, sources[1].url, "a blank title falls back to the URL")
    }

    func testAnswerRequestCarriesModeModelHeadersAndBody() async throws {
        let expected: [(SearchMode, String)] = [(.fast, "exa-fast"), (.search, "exa"), (.pro, "exa-pro"), (.research, "exa-research")]
        for (mode, model) in expected {
            let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
            let events = try await collect(backend(transport).ask(askRequest(mode: mode)))
            XCTAssertEqual(events, [searching, .textDelta("ok")])

            let answer = transport.requests[0]
            XCTAssertEqual(answer.method, "POST")
            XCTAssertEqual(answer.url.absoluteString, "https://api.exa.ai/answer")
            XCTAssertEqual(answer.header("x-api-key"), "test-key")
            XCTAssertEqual(answer.header("Accept"), "text/event-stream")
            XCTAssertEqual(answer.header("Content-Type"), "application/json")
            let body = try XCTUnwrap(answer.jsonBody)
            XCTAssertEqual(body["model"]?.string, model)
            XCTAssertEqual(body["stream"]?.bool, true)
            XCTAssertEqual(body["query"]?.string, "What is Exa?")
            XCTAssertEqual(body.object?.keys.sorted(), ["model", "query", "stream", "systemPrompt"])
            let prompt = try XCTUnwrap(body["systemPrompt"]?.string)
            XCTAssertTrue(prompt.contains("Markdown"))
            XCTAssertTrue(prompt.hasSuffix(englishRule))
            XCTAssertEqual(transport.requests.count, 2, "the follow-up-questions call follows")
        }
    }

    func testFocusAddsOnlyTheMatchingSourcePreferenceBeforeTheLanguageRule() async throws {
        let preferences: [Focus: String?] = [
            .web: nil,
            .academic: "Prefer peer-reviewed papers and scholarly sources.",
            .news: "Prefer recent reporting from established news outlets.",
            .social: "Prefer discussions on Reddit, X, Hacker News and forums.",
            .code: "Prefer official documentation, GitHub and Stack Overflow.",
        ]
        let base = "Answer in clear Markdown. Lead with the direct answer, then add brief supporting detail. "
            + "Use short paragraphs; use headings and lists only when they make the answer easier to scan."
        for (focus, preference) in preferences {
            let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
            _ = try await collect(backend(transport).ask(askRequest(focus: focus)))
            let prompt = transport.requests[0].jsonBody?["systemPrompt"]?.string
            XCTAssertEqual(prompt, ["Answer language: English (en), with the exceptions in the language rule at the end.", base, preference, englishRule].compactMap { $0 }.joined(separator: " "), "\(focus)")
        }
    }

    func testEmptyAnswerFailsInsteadOfCompleting() async throws {
        let transport = FakeTransport(responses: [sse(dataLines(citationsChunk(citationExa)))])
        let (events, failure) = await run(backend(transport).ask(askRequest()))
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[2], .status("Reading 1 sources"))
        XCTAssertEqual(failure, SearchError(.server, "Exa didn't return an answer. Try again."))
        XCTAssertEqual(transport.requests.count, 1)
    }

    // MARK: Errors

    func testInStreamErrorChunkKeepsTextAndFailsWithMappedKind() async throws {
        let transport = FakeTransport(responses: [sse(try fixture("ExaApi/answer-error-chunk.sse"))])
        let (events, failure) = await run(backend(transport).ask(askRequest()))
        XCTAssertEqual(events, [searching, .textDelta("partial")])
        XCTAssertEqual(failure, SearchError(.rateLimited, "Exa couldn't finish this answer: Slow down."))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testInStreamErrorCodesMapToKinds() async throws {
        let cases: [(String, SearchError)] = [
            (#"{"code":401,"message":"Bad key"}"#, SearchError(.unauthorized, "Your Exa API key was rejected. Check it in Settings.")),
            (#"{"code":402}"#, SearchError(.outOfCredits, "Your Exa account is out of credits. Add credits and try again.")),
            (#"{"code":500,"message":"Upstream model failed..."}"#, SearchError(.server, "Exa couldn't finish this answer: Upstream model failed.")),
            (#"{"code":503}"#, SearchError(.server, "Exa had a server error. Try again in a moment.")),
            (#"{"code":400,"message":"  "}"#, SearchError(.unknown, "Exa couldn't finish this answer.")),
            (#"{"code":1e20,"message":"Upstream error"}"#, SearchError(.unknown, "Exa couldn't finish this answer: Upstream error.")),
            (#"{"code":-9.3e18,"message":"Upstream error"}"#, SearchError(.unknown, "Exa couldn't finish this answer: Upstream error.")),
        ]
        for (error, expected) in cases {
            let chunk = #"{"tag":"ERROR","payload":{"error":"# + error + #","requestId":"r"}}"#
            let transport = FakeTransport(responses: [sse(dataLines(chunk))])
            let (events, failure) = await run(backend(transport).ask(askRequest()))
            XCTAssertEqual(events, [searching])
            XCTAssertEqual(failure, expected, error)
        }
    }

    func testHttpErrorCodesMapToKinds() async throws {
        let cases: [(Int, SearchError)] = [
            (402, SearchError(.outOfCredits, "Your Exa account is out of credits. Add credits and try again.")),
            (429, SearchError(.rateLimited, "Exa is rate-limiting requests. Try again in a moment.")),
            (500, SearchError(.server, "Exa had a server error. Try again in a moment.")),
            (503, SearchError(.server, "Exa had a server error. Try again in a moment.")),
            (400, SearchError(.unknown, "Query is too weird")),
            (404, SearchError(.unknown, "Something went wrong talking to Exa.")),
        ]
        for (status, expected) in cases {
            let body = status == 400
                ? #"{"requestId":"r","error":"  Query is too weird ","tag":"BAD_REQUEST"}"#
                : status == 404 ? "<html>not found</html>" : #"{"requestId":"r","error":"boom","tag":"ERROR"}"#
            let transport = FakeTransport(responses: [HTTPResponse(status: status, text: body)])
            let (events, failure) = await run(backend(transport).ask(askRequest()))
            XCTAssertEqual(events, [searching])
            XCTAssertEqual(failure, expected, "\(status)")
        }
    }

    func testUnexpectedServerTextIsCappedAt200Characters() async throws {
        let long = String(repeating: "e", count: 300)
        let transport = FakeTransport(responses: [HTTPResponse(status: 400, text: #"{"error":""# + long + #""}"#)])
        let (_, failure) = await run(backend(transport).ask(askRequest()))
        XCTAssertEqual(failure?.message, String(repeating: "e", count: 200))
    }

    func testNetworkFailureUsesExaCopy() async throws {
        let transport = FakeTransport { _ in throw SearchError(.network, "The Internet connection appears to be offline.") }
        let (_, failure) = await run(backend(transport).ask(askRequest()))
        XCTAssertEqual(failure, SearchError(.network, "Could not reach Exa. Check your connection and try again."))
        do {
            _ = try await backend(transport).discover(.top)
            XCTFail("expected a failure")
        } catch let error as SearchError {
            XCTAssertEqual(error.message, "Could not reach Exa. Check your connection and try again.")
        }
    }

    // MARK: Credentials

    func testUnauthorizedWithAnUnchangedKeyFailsWithoutResending() async throws {
        let credentials = exaCredentials()
        let transport = FakeTransport(responses: [httpError(401, invalidKeyBody)])
        let (events, failure) = await run(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(events, [searching])
        XCTAssertEqual(failure, SearchError(.unauthorized, "Your Exa API key was rejected. Check it in Settings."))
        XCTAssertEqual(credentials.rejectedCalls, [.apiKey(provider: .exa, key: "test-key")])
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testUnauthorizedTwiceFailsAfterOneRetryWithAChangedKey() async throws {
        let credentials = exaCredentials()
        credentials.rejectedReplacement = .apiKey(provider: .exa, key: "refreshed-key")
        let transport = FakeTransport(responses: [httpError(401, invalidKeyBody), httpError(401, invalidKeyBody)])
        let (_, failure) = await run(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(failure?.kind, .unauthorized)
        XCTAssertEqual(transport.requests.map { $0.header("x-api-key") }, ["test-key", "refreshed-key"])
        XCTAssertEqual(credentials.rejectedCalls.count, 1)
    }

    func testUnauthorizedOnceRetriesWithTheNewKeyForEveryLaterCall() async throws {
        let credentials = exaCredentials()
        credentials.rejectedReplacement = .apiKey(provider: .exa, key: "refreshed-key")
        let transport = FakeTransport(responses: [httpError(401, invalidKeyBody), sse(dataLines(textChunk("recovered"))), httpError(500)])
        let events = try await collect(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(events, [searching, .textDelta("recovered")])
        // The refused answer, its retry, then the related call.
        XCTAssertEqual(transport.requests.map { $0.header("x-api-key") }, ["test-key", "refreshed-key", "refreshed-key"])
    }

    func testAnswerKeepsTheExaKeyWhenAnotherProviderIsActive() async throws {
        let credentials = FakeCredentials([.apiKey(provider: .brave, key: "brave-key"), .apiKey(provider: .exa, key: "test-key")],
                                          active: .brave)
        let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
        _ = try await collect(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(transport.requests.map { $0.header("x-api-key") }, ["test-key", "test-key"])
    }

    func testForeignKeyIsRejectedBeforeRetryingAnUnauthorizedRequest() async throws {
        let credentials = exaCredentials()
        credentials.rejectedReplacement = .apiKey(provider: .brave, key: "brave-key")
        let transport = FakeTransport(responses: [httpError(401, invalidKeyBody), httpError(500)])
        let (_, failure) = await run(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(failure, SearchError(.unauthorized, "This request needs an Exa API key. Sign in with an API key to continue."))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testBearerCredentialFailsWithoutNetwork() async throws {
        let credentials = FakeCredentials([.bearer(provider: .exa, accessToken: "oauth-token")])
        let transport = FakeTransport(responses: [])
        let (events, failure) = await run(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(events, [searching])
        XCTAssertEqual(failure?.kind, .unauthorized)
        do {
            _ = try await backend(transport, credentials).discover(.top)
            XCTFail("expected a failure")
        } catch let error as SearchError {
            XCTAssertEqual(error.kind, .unauthorized)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testSignOutBeforeRelatedQuestionsKeepsTextAndStopsTheTurn() async throws {
        let credentials = exaCredentials()
        let body = dataLines(textChunk("answer"))
        let transport = FakeTransport { _ in
            // The user signs Exa out while the answer streams.
            credentials.byProvider = [:]
            return sse(body)
        }
        let (events, failure) = await run(backend(transport, credentials).ask(askRequest()))
        XCTAssertEqual(events, [searching, .textDelta("answer")])
        XCTAssertEqual(failure, SearchError.signedOut())
        XCTAssertEqual(transport.requests.count, 1)
    }

    // MARK: Follow-ups and related questions

    func testHistoryBuildsCompactFollowUpQuery() async throws {
        let history = [
            turn(1, "question one", "answer one"),
            turn(2, "question two", "answer two"),
            turn(3, "question three", String(repeating: "a", count: 900)),
            turn(4, "question four", "answer four"),
        ]
        let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
        _ = try await collect(backend(transport).ask(askRequest(history: history)))

        let query = try XCTUnwrap(transport.requests[0].jsonBody?["query"]?.string)
        XCTAssertEqual(query, "What is Exa?\n\nEarlier in this conversation, for context (oldest first):\n\nQ: question two\nA: answer two\n\n"
            + "Q: question three\nA: " + String(repeating: "a", count: 500) + "…\n\n"
            + "Q: question four\nA: answer four")

        var cited = turn(5, "cited question",
                         "First [1] and both [1, 2]. Read [link](https://example.com/1) and `arr[1]` [2].")
        cited.sources = [
            Source(url: "https://one.example", title: "One"),
            Source(url: "https://two.example", title: "Two"),
        ]
        let citedTransport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
        _ = try await collect(backend(citedTransport).ask(askRequest(history: [cited])))
        let citedQuery = try XCTUnwrap(citedTransport.requests[0].jsonBody?["query"]?.string)
        XCTAssertEqual(citedQuery, "What is Exa?\n\nEarlier in this conversation, for context (oldest first):\n\n"
            + "Q: cited question\nA: First and both. Read [link](https://example.com/1) and `arr[1]`.")
    }

    func testHistoryDropsOldestTurnsThatDoNotFitTheQueryBudget() async throws {
        let long = String(repeating: "q", count: 1990)
        let history = [turn(1, long, ""), turn(2, long, ""), turn(3, "last", "")]
        let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
        _ = try await collect(backend(transport).ask(askRequest(history: history)))
        let query = try XCTUnwrap(transport.requests[0].jsonBody?["query"]?.string)
        XCTAssertEqual(query, "What is Exa?\n\nEarlier in this conversation, for context (oldest first):\n\nQ: \(long)\n\nQ: last")
        XCTAssertLessThanOrEqual(query.count, 4000)
    }

    func testAnotherProvidersTurnsAreSentAsQuestionsOnly() async throws {
        var brave = turn(1, "brave question", "BRAVE-ANSWER-TEXT", provider: .brave)
        brave.sources = [Source(url: "https://brave.example", title: "BRAVE-SOURCE")]
        brave.related = ["BRAVE-RELATED"]
        let history = [brave, turn(2, "old question", "UNKNOWN-ANSWER-TEXT", provider: nil), turn(3, "exa question", "exa answer")]
        let transport = FakeTransport(responses: [sse(dataLines(textChunk("ok"))), httpError(500)])
        _ = try await collect(backend(transport).ask(askRequest(history: history)))

        XCTAssertEqual(transport.requests[0].jsonBody?["query"]?.string,
                       "What is Exa?\n\nEarlier in this conversation, for context (oldest first):\n\n"
                           + "Q: brave question\n\nQ: old question\n\nQ: exa question\nA: exa answer")
    }

    func testRelatedQuestionsComeFromASecondAnswerCall() async throws {
        let transport = FakeTransport(responses: [
            sse(dataLines(textChunk("answer"))),
            HTTPResponse(status: 200, text: try fixture("ExaApi/related.json")),
        ])
        let events = try await collect(backend(transport).ask(askRequest(history: [turn(1, "earlier", "a")])))
        XCTAssertEqual(events, [
            searching, .textDelta("answer"),
            .related(["What is Exa?", "How does Exa work?", "Who built Exa?", "Is Exa free?", "Where is Exa based?"]),
        ])

        let related = transport.requests[1]
        XCTAssertEqual(related.method, "POST")
        XCTAssertEqual(related.url.absoluteString, "https://api.exa.ai/answer")
        XCTAssertEqual(related.header("x-api-key"), "test-key")
        XCTAssertEqual(related.header("Accept"), "application/json")
        let expected: JSON = [
            "query": "What is Exa?\n\nEarlier in this conversation, for context (oldest first):\n\nQ: earlier",
            "systemPrompt": .string("Do not answer the query. Suggest three short follow-up questions the user is likely to ask next. "
                + "The query opens with the user's latest question; any earlier conversation after it is context only. " + englishRelatedRule),
            "model": "exa-fast",
            "outputSchema": [
                "type": "object",
                "description": "Follow-up questions to the query, not an answer to it.",
                "properties": ["questions": [
                    "type": "array",
                    "description": "Three short follow-up questions the user is likely to ask next, each written in English (en).",
                    "items": ["type": "string", "description": "One follow-up question, written in English (en)."],
                ]],
                "required": ["questions"],
            ],
        ]
        XCTAssertEqual(related.jsonBody, expected, "no stream flag; earlier questions but no earlier answer")
    }

    func testRelatedFailureOrEmptyListDoesNotFailTheAnswer() async throws {
        for second in [httpError(500, #"{"requestId":"r","error":"down","tag":"ERROR"}"#),
                       httpError(401, invalidKeyBody),
                       HTTPResponse(status: 200, text: #"{"requestId":"r","answer":{"questions":[]},"costDollars":{}}"#),
                       HTTPResponse(status: 200, text: #"{"requestId":"r","answer":"plain text"}"#)] {
            let transport = FakeTransport(responses: [sse(dataLines(textChunk("answer"))), second])
            let events = try await collect(backend(transport).ask(askRequest()))
            XCTAssertEqual(events, [searching, .textDelta("answer")], "\(second.status)")
        }
    }

    func testSlowRelatedQuestionsDoNotHoldTheAnswerOpen() async throws {
        let transport = SlowSendTransport(answer: sse(dataLines(textChunk("answer"))))
        let backend = ExaApiBackend(transport: transport, credentials: exaCredentials(), now: { fixedNow }, relatedTimeout: 0.05)
        let started = Date()
        let events = try await collect(backend.ask(askRequest()))
        XCTAssertEqual(events, [searching, .textDelta("answer")])
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    // MARK: Discover

    func testDiscoverRequestsRecentNewsAndMapsNewestFirst() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(status: 200, text: try fixture("ExaApi/search-news.json"))])
        let items = try await backend(transport).discover(.tech)

        XCTAssertEqual(items.map(\.title), ["Newest story", "Offset story", "Date-only story", "Older story", "Undated story"])
        XCTAssertEqual(items[0], DiscoverItem(title: "Newest story", url: "https://news.example/newest", summary: "Newest summary",
                                              publishedDate: "2026-11-21T09:00:00.000Z"))
        XCTAssertNil(items[1].summary, "a blank summary is dropped")
        XCTAssertEqual(items[3], DiscoverItem(title: "Older story", url: "https://news.example/older", summary: "Older summary",
                                              image: "https://img.example/1.jpg", favicon: "https://news.example/favicon.ico",
                                              publishedDate: "2026-11-18T10:00:00.000Z"))

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://api.exa.ai/search")
        XCTAssertEqual(request.header("x-api-key"), "test-key")
        XCTAssertEqual(request.header("Accept"), "application/json")
        XCTAssertEqual(request.header("Content-Type"), "application/json")
        let expected: JSON = [
            "query": "The latest technology and science news today",
            "category": "news",
            "numResults": 20,
            "startPublishedDate": "2026-12-02T12:00:00Z",
            "contents": ["summary": ["query": "Summarize the key news in this article in two sentences."]],
        ]
        XCTAssertEqual(request.jsonBody, expected)
    }

    func testDiscoverStartDateKeepsMillisecondsLikeJavaInstant() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(status: 200, text: #"{"requestId":"r","results":[]}"#)])
        let now = Date(timeIntervalSince1970: 1_796_472_000.25)
        let items = try await ExaApiBackend(transport: transport, credentials: exaCredentials(), now: { now }).discover(.top)
        XCTAssertTrue(items.isEmpty)
        XCTAssertEqual(transport.requests[0].jsonBody?["startPublishedDate"]?.string, "2026-12-02T12:00:00.250Z")
    }

    func testDiscoverBodyThatIsNotExaJsonIsAnError() async throws {
        for body in ["<html><body>Sign in to the Wi-Fi</body></html>", #"{"requestId":"r"}"#] {
            let transport = FakeTransport(responses: [HTTPResponse(status: 200, text: body)])
            do {
                _ = try await backend(transport).discover(.top)
                XCTFail("expected a failure for \(body)")
            } catch let error as SearchError {
                XCTAssertEqual(error, SearchError(.server, "Exa sent a reply the app couldn't read. Try again."))
            }
        }
    }

    func testDiscoverHttpErrorsMapLikeAnswers() async throws {
        let transport = FakeTransport(responses: [httpError(429)])
        do {
            _ = try await backend(transport).discover(.sports)
            XCTFail("expected a failure")
        } catch let error as SearchError {
            XCTAssertEqual(error.kind, .rateLimited)
        }
    }

    // MARK: Dates

    func testPublishedInstantAcceptsExaForms() {
        XCTAssertEqual(ExaInstant.parse("2026-12-05T12:00:00Z"), fixedNow.timeIntervalSince1970)
        XCTAssertEqual(ExaInstant.parse("2026-12-05T12:00:00.000Z"), fixedNow.timeIntervalSince1970)
        XCTAssertEqual(ExaInstant.parse("2026-12-05T14:00:00+02:00"), fixedNow.timeIntervalSince1970)
        XCTAssertEqual(ExaInstant.parse("2026-12-05T12:00Z"), fixedNow.timeIntervalSince1970)
        XCTAssertEqual(ExaInstant.parse("2026-12-05"), fixedNow.timeIntervalSince1970 - 12 * 3600)
        XCTAssertEqual(ExaInstant.parse("1969-12-31T23:59:59Z"), -1)
        for bad in [nil, "", "  ", "yesterday", "2026-13-01", "2026-02-30", "2026-12-05T12:00:00", "2026-12-05T25:00:00Z"] {
            XCTAssertNil(ExaInstant.parse(bad), bad ?? "nil")
        }
        XCTAssertEqual(ExaInstant.format(fixedNow), "2026-12-05T12:00:00Z")
        XCTAssertEqual(ExaInstant.format(Date(timeIntervalSince1970: -0.5)), "1969-12-31T23:59:59.500Z")
    }

    // MARK: Helpers

    private func backend(_ transport: HTTPTransport, _ credentials: FakeCredentials? = nil) -> ExaApiBackend {
        ExaApiBackend(transport: transport, credentials: credentials ?? exaCredentials(), now: { fixedNow })
    }

    private func exaCredentials() -> FakeCredentials { FakeCredentials([.apiKey(provider: .exa, key: "test-key")]) }

    private func askRequest(mode: SearchMode = .search, focus: Focus = .web, history: [Turn] = []) -> AskRequest {
        AskRequest(query: "What is Exa?", history: history, mode: mode, focus: focus, provider: .exa)
    }

    private func turn(_ index: Int, _ query: String, _ answer: String, provider: Provider? = .exa) -> Turn {
        Turn(id: "turn-\(index)", query: query, mode: .search, focus: .web, createdAt: Int64(index), answer: answer,
             status: .complete, provider: provider)
    }

    /// The events before the stream ended and its failure, if any.
    private func run(_ stream: AsyncThrowingStream<AnswerEvent, Error>) async -> ([AnswerEvent], SearchError?) {
        var events: [AnswerEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch let error as SearchError {
            return (events, error)
        } catch {
            XCTFail("unexpected error \(error)")
            return (events, nil)
        }
    }

    private let invalidKeyBody = #"{"requestId":"r","error":"Invalid API key","tag":"INVALID_API_KEY"}"#
    private let citationExa = #"{"title":"Exa","url":"https://exa.ai","text":"A search engine for AI."}"#

    private func textChunk(_ text: String) -> String {
        let content = JSON.string(text).text
        return #"{"choices":[{"index":0,"delta":{"role":"assistant","content":"# + content + #"},"finish_reason":null}]}"#
    }

    private func citationsChunk(_ citations: String...) -> String { #"{"citations":["# + citations.joined(separator: ",") + "]}" }
}

private func dataLines(_ payloads: String...) -> String { payloads.map { "data: \($0)\n\n" }.joined() }

private func sse(_ body: String) -> HTTPResponse {
    HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], text: body)
}

private func httpError(_ status: Int, _ body: String = #"{"requestId":"r","error":"boom","tag":"ERROR"}"#) -> HTTPResponse {
    HTTPResponse(status: status, headers: ["Content-Type": "application/json"], text: body)
}

/// Streams `answer`; every non-streamed call (the related questions) waits until cancelled.
private final class SlowSendTransport: HTTPTransport, @unchecked Sendable {
    private let inner: FakeTransport

    init(answer: HTTPResponse) { inner = FakeTransport(responses: [answer]) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await Task.sleep(nanoseconds: 30_000_000_000)
        return HTTPResponse(status: 200, text: #"{"answer":{"questions":["Later?"]}}"#)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse { try await inner.stream(request) }
}
