import Foundation
import XCTest
@testable import SearchCore

final class BraveBackendTests: XCTestCase {
    private var credentials: FakeCredentials!

    private let notice = "Your Brave Search API key's plan doesn't include Answers, so here are the top search results instead."
    private let validationBody = #"{"type":"ErrorResponse","error":{"id":"e","status":422,"code":"VALIDATION","detail":"x","meta":{}}}"#
    private let serverErrorBody = #"{"type":"ErrorResponse","error":{"id":"e","status":500,"code":"INTERNAL_ERROR","detail":"boom","meta":{}}}"#

    override func setUp() {
        super.setUp()
        credentials = FakeCredentials([.apiKey(provider: .brave, key: "test-key")])
    }

    // MARK: Helpers

    private func backend(_ transport: FakeTransport) -> BraveBackend {
        BraveBackend(transport: transport, credentials: credentials, now: { fixedNow })
    }

    private func ask(query: String = "What is Brave?", mode: SearchMode = .search, focus: Focus = .web,
                     history: [Turn] = []) -> AskRequest {
        AskRequest(query: query, history: history, mode: mode, focus: focus, provider: .brave)
    }

    private func turn(_ index: Int, _ query: String, _ answer: String, provider: Provider? = .brave) -> Turn {
        Turn(id: "turn-\(index)", query: query, mode: .search, focus: .web, createdAt: Int64(index),
             answer: answer, status: .complete, provider: provider)
    }

    private func textChunk(_ text: String) -> String {
        let chunk: JSON = ["id": "c", "object": "chat.completion.chunk", "model": "brave",
                           "choices": [["index": 0, "delta": ["role": "assistant", "content": .string(text)]]]]
        return chunk.text
    }

    private func sse(_ payloads: String...) -> String {
        payloads.map { "data: \($0)\n\n" }.joined()
    }

    private func ok(_ text: String) -> HTTPResponse { HTTPResponse(status: 200, text: text) }

    private func webBody(_ results: [(String, String)]) -> String {
        let items: [JSON] = results.enumerated().map { index, pair in
            ["type": "search_result", "title": .string(pair.0), "url": .string("https://example.com/result-\(index + 1)"),
             "description": .string(pair.1)]
        }
        let body: JSON = ["type": "search", "web": ["type": "search", "results": .array(items)]]
        return body.text
    }

    private func path(_ request: HTTPRequest) -> String { request.url.path }

    private func expectFailure(_ stream: AsyncThrowingStream<AnswerEvent, Error>,
                               file: StaticString = #filePath, line: UInt = #line) async -> (events: [AnswerEvent], error: SearchError?) {
        var events: [AnswerEvent] = []
        do {
            for try await event in stream { events.append(event) }
            XCTFail("expected a failure", file: file, line: line)
            return (events, nil)
        } catch {
            guard let failure = error as? SearchError else {
                XCTFail("unexpected \(error)", file: file, line: line)
                return (events, nil)
            }
            return (events, failure)
        }
    }

    /// Asks `request` with a key whose plan refuses Answers; returns the web search's `q` and the digest text.
    private func digest(_ request: AskRequest, body: String? = nil) async throws -> (q: String?, text: String) {
        let transport = FakeTransport(responses: [
            HTTPResponse(status: 400, text: try fixture("Brave/plan-refusal.json")),
            ok(try body ?? fixture("Brave/web-search.json")),
        ])
        let events = try await collect(backend(transport).ask(request))
        XCTAssertEqual(transport.requests.map(path), ["/res/v1/chat/completions", "/res/v1/web/search"])
        return (transport.requests.last?.query["q"], answerText(events))
    }

    // MARK: Request shape

    func testSearchRequestCarriesTheBraveAnswerShape() async throws {
        let transport = FakeTransport(responses: [ok(sse(textChunk("ok")))])

        let events = try await collect(backend(transport).ask(ask()))

        XCTAssertEqual(events, [.status("Searching the web"), .textDelta("ok")])
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://api.search.brave.com/res/v1/chat/completions")
        XCTAssertEqual(request.header("X-Subscription-Token"), "test-key")
        XCTAssertEqual(request.header("Accept"), "text/event-stream")
        XCTAssertEqual(request.header("Content-Type"), "application/json")
        let expected: JSON = [
            "model": "brave",
            "stream": true,
            "language": "en",
            "enable_citations": true,
            "web_search_options": ["search_context_size": "medium"],
            "messages": [["role": "user", "content": .string("What is Brave?\n\n" + englishReminder)]],
        ]
        XCTAssertEqual(request.jsonBody, expected)
    }

    func testModesChooseContextSizeAndResearchFlags() async throws {
        for (mode, size) in [(SearchMode.fast, "low"), (.search, "medium"), (.pro, "high")] {
            let transport = FakeTransport(responses: [ok(sse(textChunk("ok")))])
            _ = try await collect(backend(transport).ask(ask(mode: mode)))
            let body = try XCTUnwrap(transport.requests.first?.jsonBody)
            XCTAssertEqual(body["enable_citations"], true)
            XCTAssertNil(body["enable_research"])
            XCTAssertEqual(body["web_search_options"], ["search_context_size": .string(size)])
        }

        let transport = FakeTransport(responses: [ok(sse(textChunk("ok")))])
        _ = try await collect(backend(transport).ask(ask(mode: .research)))
        let research = try XCTUnwrap(transport.requests.first?.jsonBody)
        XCTAssertEqual(research["enable_research"], true)
        XCTAssertNil(research["enable_citations"])
        XCTAssertNil(research["web_search_options"])
        XCTAssertEqual(research["model"], "brave")
        XCTAssertEqual(research["stream"], true)
    }

    func testHistoryAndFocusAreFoldedIntoTheSingleUserMessage() async throws {
        let body = sse(textChunk("ok"))
        let transport = FakeTransport { _ in HTTPResponse(status: 200, text: body) }
        let brave = backend(transport)

        _ = try await collect(brave.ask(ask(query: "follow-up", history: [turn(1, "earlier question", "earlier answer")])))
        _ = try await collect(brave.ask(ask(focus: .news)))
        _ = try await collect(brave.ask(ask(focus: .code)))

        let contents = transport.requests.map { request -> String in
            let messages = request.jsonBody?["messages"]?.array ?? []
            XCTAssertEqual(messages.count, 1)
            XCTAssertEqual(messages.first?["role"], "user")
            return messages.first?["content"]?.string ?? ""
        }
        XCTAssertEqual(contents[0], "Earlier in this conversation:\n\nQ: earlier question\nA: earlier answer\n\n" +
            "Follow-up question: follow-up\n\n" + englishReminder)
        XCTAssertEqual(contents[1], "What is Brave?\n\nPrefer recent reporting from established news outlets.\n\n" + englishReminder)
        XCTAssertEqual(contents[2], "What is Brave?\n\nPrefer official documentation, GitHub and Stack Overflow.\n\n" + englishReminder)
    }

    func testAnotherProvidersTurnsAreSentAsQuestionsOnly() async throws {
        let transport = FakeTransport(responses: [ok(sse(textChunk("ok")))])
        var exa = turn(1, "exa question", "EXA-ANSWER-TEXT", provider: .exa)
        exa.sources = [Source(url: "https://exa.example", title: "EXA-SOURCE")]
        exa.related = ["EXA-RELATED"]
        let history = [exa, turn(2, "old question", "UNKNOWN-ANSWER-TEXT", provider: nil), turn(3, "brave question", "brave answer")]

        _ = try await collect(backend(transport).ask(ask(query: "follow-up", history: history)))

        let content = try XCTUnwrap(transport.requests.first?.jsonBody?["messages"]?[0]?["content"]?.string)
        XCTAssertTrue(content.contains("Q: exa question\n\nQ: old question\n\nQ: brave question\nA: brave answer\n\nFollow-up question: follow-up"), content)
        XCTAssertFalse(content.contains("EXA-"))
        XCTAssertFalse(content.contains("UNKNOWN-"))
    }

    // MARK: Stream parsing

    func testStreamsTextCitationSourcesAndIgnoresUsage() async throws {
        let transport = FakeTransport(responses: [ok(try fixture("Brave/answer-citations.sse"))])

        let events = try await collect(backend(transport).ask(ask()))

        let source = Source(url: "https://www.example.com/news/lady-gaga-discography.html",
                            title: "Lady gaga discography – example.com",
                            favicon: "https://imgs.search.brave.com/lady.png",
                            snippet: "Lady Gaga discography on Wikipedia")
        XCTAssertEqual(events, [
            .status("Searching the web"),
            .textDelta("Paris is the capital."),
            .sources([source]),
            .textDelta("[1]"),
            .textDelta(" More."),
        ])
    }

    func testSplitCitationsMatchWholeCitationsAndReuseNumbers() async throws {
        let first = #"<citation>{"url":"https://example.com/a","favicon":"https://imgs.search.brave.com/a.png","snippet":"First source"}</citation>"#
        let second = #"<citation>{"url":"https://example.org/second-article"}</citation>"#
        let glued = "Text.\(first) Next"
        let cut = glued.index(glued.range(of: "\"favicon\"")!.lowerBound, offsetBy: 5)
        let whole = FakeTransport(responses: [ok(sse(textChunk(glued), textChunk(first), textChunk(second)))])
        let split = FakeTransport(responses: [ok(sse(textChunk(String(glued[..<cut])), textChunk(String(glued[cut...])),
                                                     textChunk(first), textChunk(second)))])

        let wholeEvents = try await collect(backend(whole).ask(ask()))
        let splitEvents = try await collect(backend(split).ask(ask()))

        let a = Source(url: "https://example.com/a", title: "example.com", favicon: "https://imgs.search.brave.com/a.png", snippet: "First source")
        let b = Source(url: "https://example.org/second-article", title: "Second article – example.org")
        XCTAssertEqual(wholeEvents, [
            .status("Searching the web"),
            .textDelta("Text."),
            .sources([a]),
            .textDelta("[1]"),
            .textDelta(" Next"),
            .textDelta("[1]"),
            .sources([a, b]),
            .textDelta("[2]"),
        ])
        XCTAssertEqual(splitEvents, wholeEvents)
    }

    func testResearchProgressAnswerMarkersAndBlindspotsAreRenderedAndDoneEndsTheStream() async throws {
        let transport = FakeTransport(responses: [ok(try fixture("Brave/research.sse"))])

        let events = try await collect(backend(transport).ask(ask(mode: .research)))

        XCTAssertEqual(events, [
            .status("Searching the web"),
            .status("Searching for “brave search api”"),
            .status("Researching"),
            .status("Reading sources"),
            .status("Choosing the best sources"),
            .textDelta("Brave is a search engine."),
            .textDelta("\n\n## Knowledge gaps\n\nPricing details are sparse."),
        ])
    }

    func testEmptyAnswerFailsInsteadOfCompleting() async throws {
        let transport = FakeTransport(responses: [ok("data: [DONE]\n\n")])

        let (events, error) = await expectFailure(backend(transport).ask(ask()))

        XCTAssertEqual(events, [.status("Searching the web")])
        XCTAssertEqual(error, SearchError(.server, "Brave Search didn't return an answer. Try again."))
    }

    // MARK: Plan refusal and the web-search digest

    func testPlanRefusalFallsBackToWebSearchAndSticksPerKey() async throws {
        let transport = FakeTransport(responses: [
            HTTPResponse(status: 400, text: try fixture("Brave/plan-refusal.json")),
            ok(try fixture("Brave/web-search.json")),
            ok(try fixture("Brave/web-search.json")),
            ok(sse(textChunk("fresh answer"))),
        ])
        let brave = backend(transport)

        let events = try await collect(brave.ask(ask()))

        let sources = lastSources(events)
        XCTAssertEqual(sources, [
            Source(url: "https://example.com/brave", title: "Brave search & answers", favicon: "https://imgs.search.brave.com/favicon",
                   image: "https://imgs.search.brave.com/thumb", publishedDate: "2026-11-20T08:00:00.000Z", snippet: "Brave is & fast"),
            Source(url: "https://example.org/second", title: "Second result", favicon: "https://imgs.search.brave.com/favicon2",
                   image: "https://imgs.search.brave.com/thumb2", publishedDate: "2026-11-19T10:00:00.000Z", snippet: "Another result"),
        ])
        XCTAssertEqual(events.first, .status("Searching the web"))
        XCTAssertEqual(answerText(events),
                       "\(notice)\n\n1. **Brave search & answers** — Brave is & fast [1]\n2. **Second result** — Another result [2]")
        let web = transport.requests[1]
        XCTAssertEqual(web.method, "GET")
        XCTAssertEqual(web.url.host, "api.search.brave.com")
        XCTAssertEqual(web.url.path, "/res/v1/web/search")
        XCTAssertEqual(web.query, ["q": "What is Brave?", "count": "10", "text_decorations": "false", "result_filter": "web",
                                   "search_lang": "en"])
        XCTAssertEqual(web.header("X-Subscription-Token"), "test-key")
        XCTAssertEqual(web.header("Accept"), "application/json")

        // The refused key goes straight to web search.
        _ = try await collect(brave.ask(ask()))
        XCTAssertEqual(transport.requests.map(path), ["/res/v1/chat/completions", "/res/v1/web/search", "/res/v1/web/search"])

        // Another key tries Answers again.
        credentials.byProvider[.brave] = .apiKey(provider: .brave, key: "other-key")
        let fresh = try await collect(brave.ask(ask()))
        XCTAssertEqual(answerText(fresh), "fresh answer")
        XCTAssertEqual(transport.requests.last.map(path), "/res/v1/chat/completions")
        XCTAssertEqual(transport.requests.last?.header("X-Subscription-Token"), "other-key")
    }

    func testAnswers401WithPlanRefusalCodeFallsBackWithoutAskingForANewKey() async throws {
        let transport = FakeTransport(responses: [
            HTTPResponse(status: 401, text: #"{"error":{"status":401,"code":"OPTION_NOT_IN_PLAN"}}"#),
            ok(try fixture("Brave/web-search.json")),
        ])

        let events = try await collect(backend(transport).ask(ask()))

        XCTAssertEqual(transport.requests.map(path), ["/res/v1/chat/completions", "/res/v1/web/search"])
        XCTAssertTrue(credentials.rejectedCalls.isEmpty)
        XCTAssertTrue(answerText(events).contains("1. **Brave search & answers** — Brave is & fast [1]"))
    }

    func testResourceNotAllowedInStreamBeforeTextFallsBack() async throws {
        let transport = FakeTransport(responses: [
            ok(sse(#"{"error":{"status":403,"code":"RESOURCE_NOT_ALLOWED","detail":"no"}}"#)),
            ok(try fixture("Brave/web-search.json")),
        ])

        let events = try await collect(backend(transport).ask(ask(mode: .research)))

        XCTAssertEqual(transport.requests.map(path), ["/res/v1/chat/completions", "/res/v1/web/search"])
        XCTAssertTrue(answerText(events).hasPrefix(notice))
    }

    func testPlanRefusalAfterStreamedTextFailsInsteadOfAppendingTheFallback() async throws {
        let transport = FakeTransport(responses: [
            ok(sse(textChunk("Brave is a partial "), #"{"error":{"status":403,"code":"OPTION_NOT_IN_PLAN","detail":"Research is not in the plan."}}"#)),
            ok(try fixture("Brave/web-search.json")),
        ])

        let (events, error) = await expectFailure(backend(transport).ask(ask(mode: .research)))

        XCTAssertEqual(answerText(events), "Brave is a partial ")
        XCTAssertEqual(error, SearchError(.unknown, "Brave Search stopped this answer partway: your API key's plan doesn't include it. Try another mode."))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testWebSearchPlanRefusalExplainsThatNeitherIsIncluded() async throws {
        let transport = FakeTransport(responses: [
            HTTPResponse(status: 400, text: try fixture("Brave/plan-refusal.json")),
            HTTPResponse(status: 400, text: try fixture("Brave/plan-refusal.json")),
        ])

        let (_, error) = await expectFailure(backend(transport).ask(ask()))

        XCTAssertEqual(error, SearchError(.unknown, "Your Brave Search API key's plan includes neither Answers nor web search. Use a key from a plan that includes them."))
    }

    func testDigestOfAFirstQuestionSearchesTheQuestionAlone() async throws {
        let words = (1...60).map { "word\($0)" }.joined(separator: " ")
        let (q, _) = try await digest(ask(query: "  \(words)\n"))
        XCTAssertEqual(q, (1...50).map { "word\($0)" }.joined(separator: " "))
    }

    func testDigestOfAFollowUpSearchesWithTheEarlierQuestionsButNoAnswer() async throws {
        let history = [
            turn(1, "How does photosynthesis convert light into chemical energy?", "LEGACY-ANSWER", provider: nil),
            turn(2, "Which plants do it best?", "EXA-ANSWER cacti", provider: .exa),
            turn(3, "  which plants  do it best? ", "BRAVE-ANSWER chlorophyll [1]"),
        ]
        let (q, _) = try await digest(ask(query: "How efficient is it?", history: history))
        // A repeated question is sent once, where it was last asked.
        XCTAssertEqual(q, "How does photosynthesis convert light into chemical energy? which plants do it best? How efficient is it?")
    }

    func testDigestOfALongThreadDropsTheOldestQuestionsFirstAndKeepsTheNewOneWhole() async throws {
        func question(_ tag: String, _ count: Int) -> String { (1...count).map { "\(tag)\($0)" }.joined(separator: " ") + "?" }
        let history = (1...5).map { turn($0, question("old\($0)-", 15), "answer \($0)") }

        let (wordLimited, _) = try await digest(ask(query: question("new", 20), history: history))
        // 15 + 15 + 20 words fill Brave's 50; the question before those would not fit.
        XCTAssertEqual(wordLimited, "\(question("old4-", 15)) \(question("old5-", 15)) \(question("new", 20))")

        let byLength = (1...30).map { String(format: "longword%02ld", $0) }.joined(separator: " ")
        let longHistory = [turn(1, "Short one?", "answer 1"),
                           turn(2, (1...8).map { String(format: "earlier%02ld", $0) }.joined(separator: " "), "answer 2")]
        let (lengthLimited, _) = try await digest(ask(query: byLength, history: longHistory))
        // 329 + 1 + 79 characters would pass Brave's 400; the older, shorter question must not jump the queue.
        XCTAssertEqual(lengthLimited, byLength)
    }

    func testDigestCountsCodePoints() async throws {
        let upToTheEmoji = String(repeating: "a", count: 399) + "😀"
        let (whole, _) = try await digest(ask(query: upToTheEmoji, history: [turn(1, "Earlier question?", "answer")]))
        XCTAssertEqual(whole, upToTheEmoji)

        let (cut, _) = try await digest(ask(query: upToTheEmoji + "bcd"))
        XCTAssertEqual(cut, upToTheEmoji, "a longer question is cut after the emoji, not inside it")

        // 7 + 1 + 392 characters are Brave's 400 exactly, although 401 UTF-16 units.
        let question = String(repeating: "a", count: 391) + "😀"
        let (withEarlier, _) = try await digest(ask(query: question, history: [turn(1, "earlier", "answer")]))
        XCTAssertEqual(withEarlier, "earlier \(question)")

        let unspaced = String(repeating: "東京𠮷野家", count: 90)
        let (cjk, _) = try await digest(ask(query: unspaced))
        XCTAssertEqual(cjk, String(repeating: "東京𠮷野家", count: 80))

        let spaced = (1...60).map { "質問\($0)" }.joined(separator: "\u{3000}")
        let (ideographic, _) = try await digest(ask(query: spaced))
        XCTAssertEqual(ideographic, (1...50).map { "質問\($0)" }.joined(separator: " "))
    }

    func testDigestShowsMarkdownFromTitlesAndSnippetsAsPlainText() async throws {
        let body = webBody([
            ("# Photosynthesis [PDF] | **Guide** `v2` _notes_ 5 * 3\\",
             "## Overview [1][3] see [the docs](https://example.org/docs) and *stars* | `x` __init__ snake_case [12]"),
            ("Second", "Plain snippet"),
        ])
        let (_, text) = try await digest(ask(), body: body)

        XCTAssertEqual(text.components(separatedBy: "\n").filter { !$0.isEmpty }.dropFirst(), [
            "1. **# Photosynthesis (PDF) | Guide 'v2' notes 5 * 3** — ## Overview (1)(3) see " +
                "(the docs)(https://example.org/docs) and stars | 'x' init snake_case (12) [1]",
            "2. **Second** — Plain snippet [2]",
        ])
    }

    func testDigestTurnsAPagesFootnoteIntoText() async throws {
        let (_, text) = try await digest(ask(), body: webBody([
            ("Efficiency - Energy Education", "A car may not transport people very efficiently because of how it uses fuel.[2]"),
            ("How efficient? - IOPSpark", "Efficiency is the ratio of useful output to input."),
        ]))
        XCTAssertTrue(text.contains("\n1. **Efficiency - Energy Education** — A car may not"), text)
        XCTAssertTrue(text.contains(" because of how it uses fuel.(2) [1]\n"), text)
    }

    func testTheNoticeOpensOnlyTheFirstDigestOfAThread() async throws {
        // Earlier answers from Answers or another provider are not digests; neither is another
        // provider's answer that happens to quote the notice.
        let others = [
            turn(1, "exa question", "Exa's answer", provider: .exa),
            turn(2, "brave question", "Brave's Answers answer [1]"),
            turn(3, "parallel question", "\(notice)\n\nquoted", provider: .parallel),
        ]
        let (_, first) = try await digest(ask(query: "follow-up", history: others))
        XCTAssertTrue(first.hasPrefix("\(notice)\n\n1. **"), first)

        let shown = [turn(1, "first question", "\(notice)\n\n1. **Title** — snippet [1]"),
                     turn(2, "second question", "Exa's answer [1]", provider: .exa)]
        let (_, later) = try await digest(ask(query: "third question", history: shown))
        XCTAssertEqual(later, "1. **Brave search & answers** — Brave is & fast [1]\n2. **Second result** — Another result [2]")

        // A digest stored before turns recorded their provider counts as Brave's.
        let legacy = [turn(1, "first question", "\(notice)\n\n1. **Title** — snippet [1]", provider: nil)]
        let (_, empty) = try await digest(ask(query: "second question", history: legacy), body: webBody([]))
        XCTAssertEqual(empty, "Brave Search found no results for this question.")
    }

    // MARK: Keys and errors

    func testInvalidKeyIsRetriedOnceWithADifferentKey() async throws {
        credentials.rejectedReplacement = .apiKey(provider: .brave, key: "refreshed-key")
        let transport = FakeTransport(responses: [
            HTTPResponse(status: 422, text: try fixture("Brave/invalid-key.json")),
            ok(sse(textChunk("recovered"))),
        ])

        let events = try await collect(backend(transport).ask(ask()))

        XCTAssertEqual(events, [.status("Searching the web"), .textDelta("recovered")])
        XCTAssertEqual(credentials.rejectedCalls, [.apiKey(provider: .brave, key: "test-key")])
        XCTAssertEqual(transport.requests.map { $0.header("X-Subscription-Token") }, ["test-key", "refreshed-key"])
    }

    func testInvalidKeyWithAnUnchangedKeyIsNotResent() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(status: 422, text: try fixture("Brave/invalid-key.json"))])

        let (_, error) = await expectFailure(backend(transport).ask(ask()))

        XCTAssertEqual(error, SearchError(.unauthorized, "Your Brave Search API key was rejected. Check it in Settings."))
        XCTAssertEqual(credentials.rejectedCalls.count, 1)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testBraveBearerCredentialFailsWithoutARequest() async throws {
        credentials = FakeCredentials([.bearer(provider: .brave, accessToken: "oauth-token")])
        let transport = FakeTransport(responses: [])

        let (events, error) = await expectFailure(backend(transport).ask(ask()))
        XCTAssertEqual(events, [.status("Searching the web")])
        XCTAssertEqual(error?.kind, .unauthorized)
        XCTAssertTrue(error?.message.contains("Brave Search API key") == true)
        do {
            _ = try await backend(transport).discover(.top)
            XCTFail("expected a failure")
        } catch let failure as SearchError {
            XCTAssertEqual(failure.kind, .unauthorized)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testHTTPErrorsMapToKindsWithBraveCodesOverridingStatus() async throws {
        let cases: [(Int, String, SearchError)] = [
            (429, try fixture("Brave/rate-limited.json"), SearchError(.rateLimited, "Brave Search is rate-limiting requests. Try again in a moment.")),
            (402, try fixture("Brave/quota-limited.json"), SearchError(.outOfCredits,
                "Your Brave Search API plan has used up its credits or usage limit. Add credits or raise the limit, then try again.")),
            (429, try fixture("Brave/quota-limited.json"), SearchError(.outOfCredits,
                "Your Brave Search API plan has used up its credits or usage limit. Add credits or raise the limit, then try again.")),
            (500, serverErrorBody, SearchError(.server, "Brave Search had a server error. Try again in a moment.")),
            (502, "<html>Bad gateway</html>", SearchError(.server, "Brave Search had a server error. Try again in a moment.")),
            (422, validationBody, SearchError(.unknown, "x")),
            (418, "", SearchError(.unknown, "Something went wrong talking to Brave Search.")),
        ]
        for (status, body, expected) in cases {
            let transport = FakeTransport { _ in HTTPResponse(status: status, text: body) }
            let (_, error) = await expectFailure(backend(transport).ask(ask()))
            XCTAssertEqual(error, expected, "HTTP \(status)")
            // A 422 may be about the language field: it is asked once more without it.
            XCTAssertEqual(transport.requests.count, status == 422 ? 2 : 1)
        }
    }

    func testARejectedLanguageIsAskedOnceMoreWithoutTheField() async throws {
        let transport = FakeTransport { request in
            request.jsonBody?["language"] == nil
                ? HTTPResponse(status: 500, text: "") : HTTPResponse(status: 422, text: #"{"error":{"detail":"bad language"}}"#)
        }
        _ = await expectFailure(backend(transport).ask(ask()))
        XCTAssertEqual(transport.requests.map { $0.jsonBody?["language"] }, ["en", nil])
    }

    func testRegionalFormsFollowTheDevice() {
        func form(_ code: String, _ device: String) -> String? { BraveLanguages { device }.searchLanguage(code) }
        XCTAssertEqual(form("pt", "pt-PT"), "pt-pt")
        XCTAssertEqual(form("pt", "en-US"), "pt-br")
        XCTAssertEqual(form("zh", "zh-Hant-TW"), "zh-hant")
        XCTAssertEqual(form("zh", "zh-HK"), "zh-hant")
        XCTAssertEqual(form("zh", "zh-Hans-HK"), "zh-hans")
        XCTAssertEqual(form("nn", "nb-NO"), "nb")
        XCTAssertNil(form("fy", "en"))
        XCTAssertEqual(BraveLanguages { "zh-TW" }.appText("zh")?.knowledgeGaps, "知識空白")
        XCTAssertNil(BraveLanguages { "en" }.appText("fi"))
    }

    func testInStreamErrorAfterTextFailsWithMappedKind() async throws {
        let transport = FakeTransport(responses: [
            ok(sse(textChunk("partial"), #"{"type":"ErrorResponse","error":{"status":500,"code":"INTERNAL_ERROR","detail":"boom"}}"#)),
        ])

        let (events, error) = await expectFailure(backend(transport).ask(ask()))

        XCTAssertEqual(answerText(events), "partial")
        XCTAssertEqual(error, SearchError(.server, "Brave Search had a server error. Try again in a moment."))
    }

    func testConnectionFailureIsABraveNetworkError() async throws {
        let transport = FakeTransport { _ in throw SearchError(.network, "offline") }

        let (_, error) = await expectFailure(backend(transport).ask(ask()))

        XCTAssertEqual(error, SearchError(.network, "Could not reach Brave Search. Check your connection and try again."))
    }

    // MARK: Discover

    func testDiscoverRequestsRecentNewsAndMapsNewestFirst() async throws {
        let transport = FakeTransport(responses: [ok(try fixture("Brave/news.json"))])

        let items = try await backend(transport).discover(.tech)

        XCTAssertEqual(items, [
            DiscoverItem(title: "Newest story", url: "https://news.example/newest", summary: "Newest summary",
                         image: "https://imgs.search.brave.com/t2", favicon: "https://imgs.search.brave.com/f2",
                         publishedDate: "2026-11-22T14:30:00.000Z"),
            DiscoverItem(title: "Older & story", url: "https://news.example/older", summary: "Older summary",
                         image: "https://imgs.search.brave.com/t1", favicon: "https://imgs.search.brave.com/f1",
                         publishedDate: "2026-11-20T08:00:00.000Z"),
            DiscoverItem(title: "Undated story", url: "https://news.example/undated", summary: "No date"),
        ])
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.host, "api.search.brave.com")
        XCTAssertEqual(request.url.path, "/res/v1/news/search")
        XCTAssertEqual(request.header("X-Subscription-Token"), "test-key")
        XCTAssertEqual(request.header("Accept"), "application/json")
        // fixedNow is 2026-12-05T12:00:00Z: three calendar days back, in UTC.
        XCTAssertEqual(request.query, ["q": "technology and science news", "count": "20",
                                       "freshness": "2026-12-02to2026-12-05", "spellcheck": "false"])
        XCTAssertTrue(request.url.absoluteString.contains("q=technology%20and%20science%20news"))
    }

    func testDiscoverQueryPerTopic() async throws {
        let expected: [DiscoverTopic: String] = [.top: "world news", .business: "business and finance news",
                                                 .culture: "arts, culture and entertainment news", .sports: "sports news"]
        for (topic, query) in expected {
            let transport = FakeTransport(responses: [ok(#"{"type":"news","results":[]}"#)])
            let items = try await backend(transport).discover(topic)
            XCTAssertTrue(items.isEmpty)
            XCTAssertEqual(transport.requests.first?.query["q"], query)
        }
    }

    func testDiscoverBodyThatIsNotBraveJsonIsAnError() async throws {
        for body in ["<html><body>Sign in to the Wi-Fi</body></html>", #"{"type":"news"}"#] {
            let transport = FakeTransport(responses: [ok(body)])
            do {
                _ = try await backend(transport).discover(.top)
                XCTFail("expected a failure")
            } catch let failure as SearchError {
                XCTAssertEqual(failure, SearchError(.server, "Brave Search sent a reply the app couldn't read. Try again."))
            }
        }
    }

    func testDiscoverPlanRefusalIsUnknownNotUnauthorized() async throws {
        let transport = FakeTransport(responses: [HTTPResponse(status: 400, text: try fixture("Brave/plan-refusal.json"))])
        do {
            _ = try await backend(transport).discover(.tech)
            XCTFail("expected a failure")
        } catch let failure as SearchError {
            XCTAssertEqual(failure.kind, .unknown)
            XCTAssertTrue(failure.message.contains("news search"))
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testDiscoverInvalidKeyRetriesWithANewKeyOnceThenFails() async throws {
        credentials.rejectedReplacement = .apiKey(provider: .brave, key: "refreshed-key")
        let invalid = HTTPResponse(status: 422, text: try fixture("Brave/invalid-key.json"))
        let transport = FakeTransport(responses: [invalid, invalid])

        do {
            _ = try await backend(transport).discover(.top)
            XCTFail("expected a failure")
        } catch let failure as SearchError {
            XCTAssertEqual(failure.kind, .unauthorized)
        }
        XCTAssertEqual(transport.requests.map { $0.header("X-Subscription-Token") }, ["test-key", "refreshed-key"])
        XCTAssertEqual(transport.requests.map(path), ["/res/v1/news/search", "/res/v1/news/search"])
    }
}
