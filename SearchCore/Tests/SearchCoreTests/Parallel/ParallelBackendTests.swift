import XCTest
@testable import SearchCore

final class ParallelBackendTests: XCTestCase {
    private let key = Credential.apiKey(provider: .parallel, key: "test-key")
    private static let invalidKeyBody =
        #"{"error":{"message":"Invalid API key","type":"invalid_request_error","param":null,"code":"invalid_api_key"}}"#
    private static let liveInvalidKeyBody = #"{"code":16,"message":"Invalid API key (C.1)"}"#

    // MARK: Helpers

    private func backend(_ transport: HTTPTransport, _ credentials: FakeCredentials? = nil,
                         relatedTimeout: UInt64 = 4_000_000_000) -> ParallelBackend {
        ParallelBackend(transport: transport, credentials: credentials ?? FakeCredentials([key]), now: { fixedNow },
                        baseURL: "https://api.parallel.ai", relatedTimeoutNanoseconds: relatedTimeout)
    }

    private func ask(_ query: String = "What is Parallel?", mode: SearchMode = .search, focus: Focus = .web,
                     history: [Turn] = []) -> AskRequest {
        AskRequest(query: query, history: history, mode: mode, focus: focus, provider: .parallel)
    }

    private func turn(_ index: Int, _ query: String, _ answer: String, provider: Provider? = .parallel) -> Turn {
        Turn(id: "turn-\(index)", query: query, mode: .search, focus: .web, createdAt: Int64(index), answer: answer, provider: provider)
    }

    /// Events until the stream ends, and the error it failed with (nil when it completed).
    private func run(_ stream: AsyncThrowingStream<AnswerEvent, Error>) async -> ([AnswerEvent], Error?) {
        var events: [AnswerEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    private func sse(_ type: String, _ json: JSON) -> String { "event: \(type)\ndata: \(json.text)\n\n" }
    private func item(_ type: String, _ item: JSON) -> String { sse(type, ["type": .string(type), "sequence_number": 1, "item": item]) }
    private var messageAdded: String { item("response.output_item.added", ["id": "msg_1", "type": "message", "status": "completed"]) }
    private func delta(_ text: String) -> String {
        sse("response.output_text.delta", ["type": "response.output_text.delta", "delta": .string(text)])
    }
    private func textDone(_ text: String) -> String {
        sse("response.output_text.done", ["type": "response.output_text.done", "text": .string(text)])
    }
    private func citation(_ url: String, _ title: String, _ start: Int, _ end: Int) -> JSON {
        ["type": "url_citation", "url": .string(url), "title": .string(title),
         "start_index": .number(Double(start)), "end_index": .number(Double(end))]
    }
    private func annotation(_ url: String, _ title: String, _ start: Int, _ end: Int) -> String {
        sse("response.output_text.annotation.added",
            ["type": "response.output_text.annotation.added", "annotation": citation(url, title, start, end)])
    }
    private func completed(_ text: String, annotations: [JSON] = [], status: String = "completed") -> String {
        var content: [String: JSON] = ["type": "output_text", "text": .string(text)]
        if !annotations.isEmpty { content["annotations"] = .array(annotations) }
        let message: JSON = ["id": "msg_1", "type": "message", "role": "assistant", "content": [.object(content)]]
        return sse("response.\(status)", ["type": .string("response.\(status)"),
                                          "response": ["status": .string(status), "output": [message]]])
    }
    private func failed(_ code: String, _ message: String) -> String {
        sse("response.failed", ["type": "response.failed",
                                "response": ["status": "failed", "error": ["code": .string(code), "message": .string(message)]]])
    }
    private func webSearch(_ id: String, _ action: JSON? = nil) -> JSON {
        var object: [String: JSON] = ["id": .string(id), "type": "web_search_call", "status": "completed"]
        if let action { object["action"] = action }
        return .object(object)
    }

    /// Streamed answers get `answer`; the follow-up request gets `related`.
    private func transport(answer: HTTPResponse, related: HTTPResponse = HTTPResponse(status: 500, text: #"{"error":{"message":"boom"}}"#)) -> FakeTransport {
        FakeTransport { request in request.jsonBody?["stream"]?.bool == true ? answer : related }
    }

    private func sseResponse(_ body: String) -> HTTPResponse {
        HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], text: body)
    }

    private func okStream(_ text: String) -> String {
        sse("response.created", ["type": "response.created"]) + messageAdded + textDone(text)
    }

    // MARK: Streaming

    func testFullStreamEmitsStatusesSourcesTextAndRelated() async throws {
        let fake = transport(answer: sseResponse(try fixture("Parallel/full-stream.sse")),
                             related: HTTPResponse(status: 200, text: try fixture("Parallel/related-message.json")))
        let events = try await collect(backend(fake).ask(ask()))
        XCTAssertEqual(events, [
            .status("Searching the web"),
            .status("Searching for “parallel ai”"),
            .status("Writing the answer"),
            .sources([Source(url: "https://example.com/report", title: "example.com")]),
            .sources([Source(url: "https://docs.parallel.ai", title: "Parallel Docs"),
                      Source(url: "https://example.com/report", title: "example.com")]),
            .textDelta("Parallel[1] search works."),
            .related(["What else can Parallel do?", "How does it cite sources?", "Can I focus on academic papers?"]),
        ])
    }

    func testAnnotationSpanningSplitDeltasMarksTheJoinedText() async throws {
        let body = messageAdded + delta("Alpha ") + delta("beta gamma") + delta(" delta.")
            + annotation("https://example.com/span", "Span", 3, 16) + textDone("Alpha beta gamma delta.")
        let events = try await collect(backend(transport(answer: sseResponse(body))).ask(ask()))
        XCTAssertEqual(lastSources(events).map(\.url), ["https://example.com/span"])
        XCTAssertEqual(answerText(events), "Alpha beta gamma[1] delta.")
        XCTAssertFalse(events.contains { if case .related = $0 { return true }; return false })
    }

    func testCompletedOutputIsFallbackWhenNoTextEvents() async throws {
        let body = sse("response.created", ["type": "response.created"])
            + completed("Completed text.", annotations: [citation("https://example.com/completed", "Completed", 0, 9)])
        let events = try await collect(backend(transport(answer: sseResponse(body))).ask(ask()))
        XCTAssertEqual(events, [
            .status("Searching the web"),
            .sources([Source(url: "https://example.com/completed", title: "Completed")]),
            .textDelta("Completed[1] text."),
        ])
    }

    func testWebActionOnlyOnDoneIsHandledAndStreamEndFlushes() async throws {
        let body = item("response.output_item.added", webSearch("ws_1"))
            + item("response.output_item.done", webSearch("ws_1", ["type": "open_page", "url": "https://example.com/late"]))
            + textDone("Late page.")
        let events = try await collect(backend(transport(answer: sseResponse(body))).ask(ask()))
        let late = [Source(url: "https://example.com/late", title: "example.com")]
        XCTAssertEqual(events, [
            .status("Searching the web"), .sources(late), .status("Reading 1 source"), .sources(late), .textDelta("Late page."),
        ])

        let unterminated = messageAdded + delta("ends without done")
        let more = try await collect(backend(transport(answer: sseResponse(unterminated))).ask(ask()))
        XCTAssertEqual(answerText(more), "ends without done")
    }

    func testDoneMarkerEndsTheAnswer() async throws {
        let body = okStream("answer") + "data: [DONE]\n\n" + delta(" never")
        let events = try await collect(backend(transport(answer: sseResponse(body))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer"), .textDelta("answer")])
    }

    func testEmptyAnswerFails() async {
        let (_, error) = await run(backend(transport(answer: sseResponse(sse("response.created", ["type": "response.created"])))).ask(ask()))
        XCTAssertEqual(error as? SearchError, SearchError(.server, "Parallel didn't return an answer. Try again."))
    }

    // MARK: Request shapes

    func testAnswerRequestCarriesModeEffortAndInstructions() async throws {
        let expected: [(SearchMode, String)] = [(.fast, "low"), (.search, "medium"), (.pro, "high"), (.research, "high")]
        for (mode, effort) in expected {
            let fake = transport(answer: sseResponse(okStream("ok")))
            _ = try await collect(backend(fake).ask(ask(mode: mode)))
            let request = fake.requests[0]
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.absoluteString, "https://api.parallel.ai/v1/responses")
            XCTAssertEqual(request.header("Accept"), "text/event-stream")
            XCTAssertEqual(request.header("x-api-key"), "test-key")
            XCTAssertNil(request.header("Authorization"))
            let body = try XCTUnwrap(request.jsonBody)
            XCTAssertEqual(body["model"], "parallel")
            XCTAssertEqual(body["reasoning"]?["effort"]?.string, effort)
            XCTAssertEqual(body["stream"], true)
            XCTAssertEqual(body["input"], .string("What is Parallel?\n\n" + englishReminder))
            XCTAssertNil(body["tools"])
            let instructions = try XCTUnwrap(body["instructions"]?.string)
            XCTAssertTrue(instructions.hasPrefix(parallelOpening + " Answer in clear Markdown."))
            XCTAssertTrue(instructions.contains("citations are attached separately."))
            XCTAssertTrue(instructions.hasSuffix(englishRule))
            XCTAssertEqual(instructions.contains("Write an in-depth report:"), mode == .research)
            XCTAssertFalse(instructions.contains("Prefer "))
        }
    }

    func testFocusAddsHintsAndDomainToolsOnlyForAcademicAndSocial() async throws {
        let hints: [Focus: String] = [
            .academic: "Prefer peer-reviewed papers and scholarly sources.",
            .news: "Prefer recent reporting from established news outlets.",
            .social: "Prefer discussions on Reddit, X, Hacker News and forums.",
            .code: "Prefer official documentation, GitHub and Stack Overflow.",
        ]
        for focus in [Focus.academic, .news, .social, .code] {
            let fake = transport(answer: sseResponse(okStream("ok")))
            _ = try await collect(backend(fake).ask(ask(focus: focus)))
            let body = try XCTUnwrap(fake.requests[0].jsonBody)
            XCTAssertEqual(body["instructions"]?.string, parallelOpening + " " + ParallelBackend.baseInstructions + " " + hints[focus]! + " " + englishRule)
            switch focus {
            case .academic, .social:
                let tool = try XCTUnwrap(body["tools"]?[0])
                XCTAssertEqual(tool["type"], "web_search")
                let domains = tool["filters"]?["allowed_domains"]?.array?.compactMap(\.string)
                XCTAssertEqual(domains, focus == .academic ? ParallelBackend.academicDomains : ParallelBackend.socialDomains)
                if focus == .academic {
                    XCTAssertEqual(domains?.count, 24)
                    XCTAssertEqual(domains?.first, "arxiv.org")
                    XCTAssertEqual(domains?.last, ".edu")
                } else {
                    XCTAssertEqual(domains?.count, 11)
                    XCTAssertEqual(domains?.first, "reddit.com")
                    XCTAssertEqual(domains?.last, "youtube.com")
                }
            default:
                XCTAssertNil(body["tools"])
            }
        }
    }

    func testHistoryBecomesMessagesOfTheLastThreeTurns() async throws {
        let literal = "Read items[0], `values[1]` and [1](https://example.com/docs).\n```\nvalues[1]\n```"
        var fourth = turn(4, "question four", "\(literal)\nSources [1, 2]")
        fourth.sources = [Source(url: "https://a.example", title: "A"), Source(url: "https://b.example", title: "B")]
        let history = [
            turn(1, "question one", "answer one"),
            turn(2, "question two", "No sources [1]"),
            turn(3, "question three", String(repeating: "a", count: 1600)),
            fourth,
        ]
        let fake = transport(answer: sseResponse(okStream("ok")))
        _ = try await collect(backend(fake).ask(ask("What next?", history: history)))

        let input = try XCTUnwrap(fake.requests[0].jsonBody?["input"]?.array)
        XCTAssertEqual(input.compactMap { $0["role"]?.string },
                       ["user", "assistant", "user", "assistant", "user", "assistant", "user"])
        let contents = input.compactMap { $0["content"]?.string }
        XCTAssertFalse(contents.contains { $0.contains("question one") })
        XCTAssertEqual(contents[0], "question two")
        XCTAssertEqual(contents[1], "No sources [1]")
        XCTAssertEqual(contents[2], "question three")
        XCTAssertEqual(contents[3], String(repeating: "a", count: 1500) + "…")
        XCTAssertEqual(contents[5], "\(literal)\nSources")
        XCTAssertEqual(contents[6], "What next?\n\n" + englishReminder)
    }

    func testHistoryDropsOldestTurnsOverBudget() async throws {
        let history = [
            turn(1, String(repeating: "x", count: 8000), ""),
            turn(2, String(repeating: "y", count: 8000), ""),
            turn(3, String(repeating: "z", count: 8000), ""),
        ]
        let fake = transport(answer: sseResponse(okStream("ok")))
        _ = try await collect(backend(fake).ask(ask("What next?", history: history)))
        let input = try XCTUnwrap(fake.requests[0].jsonBody?["input"]?.array)
        XCTAssertEqual(input.compactMap { $0["content"]?.string },
                       [String(repeating: "y", count: 8000), String(repeating: "z", count: 8000), "What next?\n\n" + englishReminder])
    }

    func testAnotherProvidersTurnsAreSentAsQuestionsOnly() async throws {
        var brave = turn(1, "brave question", "BRAVE-ANSWER-TEXT", provider: .brave)
        brave.sources = [Source(url: "https://brave.example", title: "BRAVE-SOURCE")]
        brave.related = ["BRAVE-RELATED"]
        let history = [brave, turn(2, "old question", "UNKNOWN-ANSWER-TEXT", provider: nil), turn(3, "parallel question", "parallel answer")]
        let fake = transport(answer: sseResponse(okStream("ok")))
        _ = try await collect(backend(fake).ask(ask("What next?", history: history)))
        let input = try XCTUnwrap(fake.requests[0].jsonBody?["input"])
        XCTAssertEqual(input, [
            ["role": "user", "content": "brave question"],
            ["role": "user", "content": "old question"],
            ["role": "user", "content": "parallel question"],
            ["role": "assistant", "content": "parallel answer"],
            ["role": "user", "content": .string("What next?\n\n" + englishReminder)],
        ])
    }

    func testAccountTokenUsesTheApiKeyHeader() async throws {
        let fake = transport(answer: sseResponse(okStream("bearer")))
        let credentials = FakeCredentials([.bearer(provider: .parallel, accessToken: "oauth-token")])
        _ = try await collect(backend(fake, credentials).ask(ask()))
        XCTAssertEqual(fake.requests.map { $0.header("x-api-key") }, ["oauth-token", "oauth-token"])
        XCTAssertNil(fake.requests[0].header("Authorization"))
    }

    // MARK: Follow-up questions

    func testRelatedRequestUsesLowEffortJsonSchema() async throws {
        let fake = transport(answer: sseResponse(okStream("answer")),
                             related: HTTPResponse(status: 200, text: try fixture("Parallel/related-top-level.json")))
        let events = try await collect(backend(fake).ask(ask()))
        XCTAssertEqual(events, [
            .status("Searching the web"), .status("Writing the answer"), .textDelta("answer"),
            .related(["What next?", "How does Parallel search?", "Can I filter domains?"]),
        ])

        XCTAssertEqual(fake.requests.count, 2)
        let related = fake.requests[1]
        XCTAssertEqual(related.method, "POST")
        XCTAssertEqual(related.url.absoluteString, "https://api.parallel.ai/v1/responses")
        XCTAssertEqual(related.header("Accept"), "application/json")
        XCTAssertEqual(related.header("x-api-key"), "test-key")
        let body = try XCTUnwrap(related.jsonBody)
        XCTAssertEqual(body, [
            "model": "parallel",
            "reasoning": ["effort": "low"],
            "instructions": .string(ParallelBackend.relatedInstructions + " " + englishRelatedRule),
            "input": "What is Parallel?",
            "text": [
                "format": [
                    "type": "json_schema",
                    "name": "follow_up_questions",
                    "schema": [
                        "type": "object",
                        "properties": ["questions": [
                            "type": "array",
                            "description": "3 short follow-up questions, each written in English (en).",
                            "items": ["type": "string", "description": "One follow-up question written in English (en)."],
                        ]],
                        "required": ["questions"],
                        "additionalProperties": false,
                    ],
                ],
            ],
        ])
    }

    func testRelatedFailuresKeepTheAnswer() async throws {
        let failures = [
            HTTPResponse(status: 500, text: #"{"error":{"message":"down"}}"#),
            HTTPResponse(status: 401, text: ""),
            HTTPResponse(status: 200, text: #"{"output_text":"{\"questions\":[]}"}"#),
            HTTPResponse(status: 200, text: "not json"),
        ]
        for related in failures {
            let fake = transport(answer: sseResponse(okStream("answer")), related: related)
            let events = try await collect(backend(fake).ask(ask()))
            XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer"), .textDelta("answer")])
            XCTAssertEqual(fake.requests.count, 2)
        }
    }

    func testSignOutBeforeRelatedRequestFailsTheAsk() async {
        let credentials = FakeCredentials([key])
        let answer = sseResponse(okStream("answer"))
        let fake = FakeTransport { _ in
            credentials.byProvider = [:]
            return answer
        }
        let (_, error) = await run(backend(fake, credentials).ask(ask()))
        XCTAssertEqual((error as? SearchError)?.kind, .unauthorized)
        XCTAssertEqual(fake.requests.count, 1)
    }

    func testSlowRelatedQuestionsDoNotHoldTheAnswerOpen() async throws {
        let inner = transport(answer: sseResponse(okStream("answer")),
                              related: HTTPResponse(status: 200, text: try fixture("Parallel/related-top-level.json")))
        let events = try await collect(backend(SlowSendTransport(inner: inner), relatedTimeout: 100_000_000).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer"), .textDelta("answer")])
    }

    // MARK: Errors

    func testUnauthorizedOnceRetriesWithANewCredential() async throws {
        let credentials = FakeCredentials([key])
        credentials.rejectedReplacement = .apiKey(provider: .parallel, key: "refreshed-key")
        let fake = FakeTransport(responses: [
            HTTPResponse(status: 401, text: Self.invalidKeyBody),
            sseResponse(okStream("recovered")),
            HTTPResponse(status: 500, text: ""),
        ])
        let events = try await collect(backend(fake, credentials).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer"), .textDelta("recovered")])
        XCTAssertEqual(credentials.rejectedCalls, [key])
        XCTAssertEqual(fake.requests.map { $0.header("x-api-key") }, ["test-key", "refreshed-key", "refreshed-key"])
    }

    func testUnauthorizedWithAnUnchangedKeyFailsWithoutResending() async {
        for body in [Self.invalidKeyBody, Self.liveInvalidKeyBody] {
            let credentials = FakeCredentials([key])
            let fake = FakeTransport(responses: [HTTPResponse(status: 401, text: body)])
            let (events, error) = await run(backend(fake, credentials).ask(ask()))
            XCTAssertEqual(events, [.status("Searching the web")])
            XCTAssertEqual(error as? SearchError, SearchError(.unauthorized, "Parallel rejected your API key. Sign in again to continue."))
            XCTAssertEqual(credentials.rejectedCalls, [key])
            XCTAssertEqual(fake.requests.count, 1)
        }
    }

    func testUnauthorizedTwiceFailsAfterOneRetry() async {
        let credentials = FakeCredentials([key])
        credentials.rejectedReplacement = .bearer(provider: .parallel, accessToken: "refreshed-token")
        let fake = FakeTransport(responses: [
            HTTPResponse(status: 401, text: Self.invalidKeyBody),
            HTTPResponse(status: 401, text: Self.invalidKeyBody),
        ])
        let (_, error) = await run(backend(fake, credentials).ask(ask()))
        XCTAssertEqual((error as? SearchError)?.kind, .unauthorized)
        XCTAssertEqual(credentials.rejectedCalls.count, 1)
        XCTAssertEqual(fake.requests.map { $0.header("x-api-key") }, ["test-key", "refreshed-token"])
    }

    func testRetryCredentialOfAnotherProviderIsNeverSent() async {
        let credentials = FakeCredentials([key])
        credentials.rejectedReplacement = .apiKey(provider: .exa, key: "exa-key")
        let fake = FakeTransport(responses: [HTTPResponse(status: 401, text: Self.invalidKeyBody)])
        let (_, error) = await run(backend(fake, credentials).ask(ask()))
        XCTAssertEqual(error as? SearchError, SearchError(.unauthorized, "Sign in to Parallel to continue."))
        XCTAssertEqual(fake.requests.count, 1)
    }

    func testSignedOutFailsWithoutNetwork() async {
        let fake = FakeTransport(responses: [])
        let credentials = FakeCredentials([.apiKey(provider: .exa, key: "exa-key")])
        let (events, error) = await run(backend(fake, credentials).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web")])
        XCTAssertEqual((error as? SearchError)?.kind, .unauthorized)
        do {
            _ = try await backend(fake, credentials).discover(.top)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? SearchError)?.kind, .unauthorized)
        }
        XCTAssertEqual(fake.requests.count, 0)
    }

    func testHttpErrorCodesMapToKinds() async {
        let cases: [(Int, SearchError)] = [
            (402, SearchError(.outOfCredits, "Your Parallel account is out of credits. Add credits at platform.parallel.ai and try again.")),
            (429, SearchError(.rateLimited, "Parallel is rate-limiting requests. Try again in a moment.")),
            (408, SearchError(.server, "Parallel had a server error. Try again in a moment.")),
            (500, SearchError(.server, "Parallel had a server error. Try again in a moment.")),
            (503, SearchError(.server, "Parallel had a server error. Try again in a moment.")),
            (400, SearchError(.unknown, "Parallel rejected the request: The model is unavailable")),
            (404, SearchError(.unknown, "Something went wrong talking to Parallel.")),
        ]
        for (status, expected) in cases {
            let body = status == 404 ? "<html>nope</html>"
                : #"{"error":{"message":"The model is unavailable","type":"invalid_request_error","param":null,"code":null}}"#
            let fake = FakeTransport(responses: [HTTPResponse(status: status, text: body)])
            let (events, error) = await run(backend(fake).ask(ask()))
            XCTAssertEqual(events, [.status("Searching the web")])
            XCTAssertEqual(error as? SearchError, expected, "HTTP \(status)")
            XCTAssertEqual(fake.requests.count, 1)
        }
    }

    func testConnectionFailureMapsToNetwork() async {
        let fake = FakeTransport { _ in throw SearchError(.network, "offline") }
        let (_, error) = await run(backend(fake).ask(ask()))
        XCTAssertEqual(error as? SearchError, SearchError(.network, "Could not reach Parallel. Check your connection and try again."))
    }

    func testResponseFailedAfterDeltasEmitsNoText() async throws {
        let (events, error) = await run(backend(transport(answer: sseResponse(try fixture("Parallel/failed-stream.sse")))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer")])
        XCTAssertEqual(error as? SearchError, SearchError(.server, "Parallel could not finish this answer: The research failed"))
    }

    func testStreamFailuresAfterTextDoneKeepTheText() async {
        let quota = textDone("Partial.") + failed("insufficient_quota", "No credits")
        var (events, error) = await run(backend(transport(answer: sseResponse(quota))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .textDelta("Partial.")])
        XCTAssertEqual((error as? SearchError)?.kind, .outOfCredits)

        let rate = textDone("Partial.") + sse("error", ["type": "error", "code": "rate_limit_exceeded"])
        (events, error) = await run(backend(transport(answer: sseResponse(rate))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .textDelta("Partial.")])
        XCTAssertEqual(error as? SearchError, SearchError(.rateLimited, "Parallel is rate-limiting requests. Try again in a moment."))

        let nested = messageAdded + textDone("") + sse("error", ["type": "error", "error": ["code": 401, "message": "bad key"]])
        (events, error) = await run(backend(transport(answer: sseResponse(nested))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .status("Writing the answer")])
        XCTAssertEqual((error as? SearchError)?.kind, .unauthorized)
    }

    func testIncompleteUsesFinalTextAndFails() async {
        var (events, error) = await run(backend(transport(answer: sseResponse(delta("Par") + completed("Partial.", status: "incomplete")))).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web"), .textDelta("Partial.")])
        XCTAssertEqual(error as? SearchError, SearchError(.server, "Parallel returned an incomplete answer. Try again."))

        let final = completed("One. Two.", annotations: [citation("https://example.com/two", "Two", 5, 8)], status: "incomplete")
        (events, error) = await run(backend(transport(answer: sseResponse(textDone("One. ") + final))).ask(ask()))
        XCTAssertEqual(events, [
            .status("Searching the web"),
            .textDelta("One. "),
            .sources([Source(url: "https://example.com/two", title: "Two")]),
            .textDelta("Two[1]."),
        ])
        XCTAssertEqual((error as? SearchError)?.kind, .server)
    }

    // MARK: Discover

    func testDiscoverRequestsRecentNewsAndMapsCleanedNewestFirst() async throws {
        let fake = FakeTransport { _ in HTTPResponse(status: 200, text: try fixture("Parallel/discover-tech.json")) }
        let items = try await backend(fake).discover(.tech)

        XCTAssertEqual(items.map(\.title), ["Newest story", "Middle story", "Older story", "Undated story"])
        XCTAssertEqual(items[0].url, "https://news.example/newest")
        XCTAssertEqual(items[0].summary, "Fresh details about the launch")
        XCTAssertEqual(items[0].publishedDate, "2026-11-21T09:00:00+00:00")
        XCTAssertNil(items[0].image)
        XCTAssertNil(items[0].favicon)
        XCTAssertEqual(items[2].summary, "Older body text")
        XCTAssertEqual(items[2].publishedDate, "2026-11-18T10:00:00.000Z")
        let middle = try XCTUnwrap(items[1].summary)
        XCTAssertTrue(middle.hasSuffix("…"))
        XCTAssertLessThanOrEqual(middle.count, 301)
        XCTAssertNil(items[3].summary)
        XCTAssertNil(items[3].publishedDate)

        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://api.parallel.ai/v1/search")
        XCTAssertEqual(request.header("Accept"), "application/json")
        XCTAssertEqual(request.header("x-api-key"), "test-key")
        XCTAssertEqual(request.jsonBody, [
            "objective": "The latest technology and science news today. Only news articles published in the last three days.",
            "search_queries": ["technology news", "science news"],
            "advanced_settings": ["max_results": 20, "source_policy": ["after_date": "2026-12-02"]],
        ])
    }

    func testDiscoverAfterDateIsThreeUtcCalendarDaysBack() {
        // 2026-03-01T00:30:00Z: still 1 March in UTC, three days back crosses February.
        XCTAssertEqual(ParallelBackend.afterDate(Date(timeIntervalSince1970: 1_772_325_000)), "2026-02-26")
    }

    func testDiscoverBodyThatIsNotParallelJsonIsAnError() async throws {
        for body in ["<html><body>Sign in to the Wi-Fi</body></html>", #"{"search_id":"s"}"#] {
            let fake = FakeTransport { _ in HTTPResponse(status: 200, text: body) }
            do {
                _ = try await backend(fake).discover(.top)
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? SearchError, SearchError(.server, "Parallel sent a reply the app couldn't read. Try again."))
            }
        }
        let empty = FakeTransport { _ in HTTPResponse(status: 200, text: #"{"search_id":"s","results":[]}"#) }
        let items = try await backend(empty).discover(.top)
        XCTAssertEqual(items, [])
    }

    func testDiscoverErrorsMapLikeAnswers() async {
        let fake = FakeTransport(responses: [HTTPResponse(status: 429, text: "")])
        do {
            _ = try await backend(fake).discover(.sports)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? SearchError)?.kind, .rateLimited)
        }
    }
}

/// Delays every non-streamed request (the follow-up questions call) until it is cancelled.
private struct SlowSendTransport: HTTPTransport {
    let inner: FakeTransport

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await Task.sleep(nanoseconds: 10_000_000_000)
        return try await inner.send(request)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        try await inner.stream(request)
    }
}

private let parallelOpening =
    "Write the entire answer in English (en) unless the user's latest question explicitly asks for another language."
