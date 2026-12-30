import Foundation
import XCTest
@testable import SearchCore

final class ExaMcpBackendTests: XCTestCase {
    private var server: McpFakeServer!
    private var auth: McpFakeAuth!
    private let question = AskRequest(query: "How do lithium-ion batteries degrade over time?", mode: .search, focus: .web, provider: .exa)
    private let runId = "agent_run_01kfx3q9d2e8v7w6t5s4r3p2n1"

    override func setUpWithError() throws {
        server = try McpFakeServer()
        auth = McpFakeAuth()
    }

    private func backend(credentials: CredentialSource? = nil, researchLimit: TimeInterval = 30 * 60) -> ExaMcpBackend {
        ExaMcpBackend(transport: server, credentials: credentials ?? auth, now: { fixedNow },
                      endpoint: "https://mcp.exa.ai/mcp", statusInterval: 0.05, pollInterval: 0.01,
                      researchLimit: researchLimit)
    }

    private func scriptSearch() throws {
        let result = try fixture("ExaMcp/web_search_result.json")
        server.onTool(McpToolNames.webSearch) { [server] in server!.result($0, result) }
    }

    private func scriptAgentCompletesAfterOnePoll() throws {
        let running = try fixture("ExaMcp/agent_running_result.json")
        let completed = try fixture("ExaMcp/agent_completed_result.json")
        let notifications = JSON.parse(try fixture("ExaMcp/agent_progress_notifications.json"))!.array!.map(\.text)
        let server = self.server!
        server.onTool(
            McpToolNames.agentRun,
            { server.result($0, running, notifications: notifications) },
            { server.result($0, completed) }
        )
    }

    private func error(_ body: () async throws -> Void) async -> SearchError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? SearchError
        }
    }

    private static func status401() throws -> McpReply {
        .response(HTTPResponse(status: 401, headers: ["Content-Type": "application/json",
                                                       "WWW-Authenticate": #"Bearer error="invalid_token""#],
                               text: try fixture("ExaMcp/invalid_token_401.json")))
    }

    // MARK: Answer pipeline

    func testAskSearchesFirstThenWaitsOnTheAgentRunAndEmitsItsAnswer() async throws {
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        let events = try await collect(backend().ask(question))

        XCTAssertEqual(events[0], .status("Searching the web"))
        guard case let .sources(searchSources) = events[1] else { return XCTFail("\(events[1])") }
        XCTAssertEqual(searchSources.count, 4)
        XCTAssertEqual(searchSources[0].publishedDate, "2021-03-22T04:35:52.000Z")
        XCTAssertNil(searchSources[1].publishedDate)
        XCTAssertEqual(searchSources[3].url, "https://www.annualreviews.org/content/journals/10.1146/annurev-matsci-080522-104112")
        XCTAssertEqual(events[2], .status("Reading 4 sources"))
        // The Agent's progress notifications ("… 2 sources …") move the status line.
        XCTAssertTrue(events.contains(.status("Reading 2 sources")))

        let agentSources = lastSources(events)
        XCTAssertEqual(agentSources.map(\.url), [
            "https://pubs.rsc.org/cp/article/23/14/8200/720730/Lithium-ion-battery-degradation-what-you-need-to",
            "https://faraday.ac.uk/wp-content/uploads/2021/04/Faraday_Insights_10_web_FINAL.pdf",
            "https://batteryuniversity.com/article/bu-808-how-to-prolong-lithium-based-batteries",
        ])
        // A cited page that the search also found keeps the search's date, author and snippet.
        XCTAssertEqual(agentSources[0].publishedDate, "2021-03-22T04:35:52.000Z")
        XCTAssertEqual(agentSources[0].title, "Lithium ion battery degradation: what you need to know")
        XCTAssertNotNil(agentSources[0].snippet)
        XCTAssertNil(agentSources[2].publishedDate)

        let deltas = events.compactMap { event -> String? in if case let .textDelta(t) = event { return t }; return nil }
        XCTAssertEqual(deltas.count, 5)
        XCTAssertEqual(answerText(events),
                       "Lithium-ion batteries degrade through a few coupled mechanisms [1].\n\n## Main mechanisms\n\n" +
                           "- **SEI growth** consumes cyclable lithium [1][2].\n- **Lithium plating** at low temperature or fast charge [1].\n\n" +
                           "## What speeds it up\n\nHeat, high state of charge and fast charging [3].")
        XCTAssertEqual(events.last, .related([
            "How can I slow down battery degradation on my phone?",
            "What is lithium plating and why is it dangerous?",
            "Do solid-state batteries degrade less?",
        ]))

        let search = try XCTUnwrap(server.toolCalls(McpToolNames.webSearch).first?.arguments)
        XCTAssertEqual(search["query"], "How do lithium-ion batteries degrade over time?")
        XCTAssertEqual(search["numResults"], 8)
        XCTAssertTrue(search["objective"]?.string?.hasPrefix("Find pages that directly answer: \"How do lithium-ion") == true)

        let agentCalls = server.toolCalls(McpToolNames.agentRun)
        XCTAssertEqual(agentCalls.count, 2)
        let create = try XCTUnwrap(agentCalls[0].arguments)
        XCTAssertEqual(create["query"], .string("How do lithium-ion batteries degrade over time?\n\n" + englishReminder))
        XCTAssertEqual(create["effort"], "low")
        XCTAssertEqual(Set(create["outputSchema"]?["properties"]?.object?.keys ?? [:].keys), ["answer", "sources", "relatedQuestions"])
        XCTAssertEqual(create["outputSchema"], McpRequests.answerSchema(AskRequest(query: "", provider: .exa)))
        XCTAssertTrue(create["systemPrompt"]?.string?.hasSuffix(englishRule + " " + englishRelatedRule) == true)
        XCTAssertNotNil(agentCalls[0].params?["_meta"]?["progressToken"]?.string)
        XCTAssertEqual(agentCalls[1].arguments, ["runId": .string(runId)])
    }

    func testARunWithNoUsableSourcesReplacesTheSearchResults() async throws {
        try scriptSearch()
        let run = #"{"status":"completed","id":"agent_run_1","output":{"structured":{"answer":"X [1]","sources":[{"url":"javascript:alert(1)"}]}}}"#
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { server.result($0, #"{"content":[{"type":"text","text":"done"}],"structuredContent":\#(run)}"#) }

        let events = try await collect(backend().ask(question))

        let lists = events.compactMap { event -> [Source]? in if case let .sources(s) = event { return s }; return nil }
        XCTAssertEqual(lists.first?.count, 4)
        // The answer's [1] must not point at an unrelated search result.
        XCTAssertEqual(lists.last, [])
        XCTAssertEqual(answerText(events), "X [1]")
    }

    func testDuplicateAgentSourcesAreFoldedAndMarkersRenumbered() async throws {
        try scriptSearch()
        let run: JSON = [
            "status": "completed", "id": "r",
            "output": ["structured": [
                "answer": "A [1]. B [2]. C [3]. D [4]. `[2]`",
                "sources": [
                    ["url": "https://a.example/x", "title": "A"],
                    ["url": "https://www.a.example/x/", "title": "A again"],
                    ["url": "mailto:someone@example.org", "title": "Bad"],
                ],
                "relatedQuestions": [" One? ", "One?", ""],
            ]],
        ]
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { server.result($0, #"{"content":[],"structuredContent":\#(run.text)}"#) }

        let events = try await collect(backend().ask(question))

        XCTAssertEqual(lastSources(events).map(\.url), ["https://a.example/x"])
        XCTAssertEqual(answerText(events), "A [1]. B [1]. C. D [4]. `[2]`")
        XCTAssertEqual(events.last, .related(["One?"]))
    }

    func testHandshakeOpensOneSessionAndReusesItsHeaders() async throws {
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()
        let backend = backend()

        _ = try await collect(backend.ask(question))
        _ = try await collect(backend.ask(question))

        let initializes = server.calls("initialize")
        XCTAssertEqual(initializes.count, 1)
        let initialize = try XCTUnwrap(initializes.first)
        XCTAssertEqual(initialize.request.method, "POST")
        XCTAssertEqual(initialize.request.url.absoluteString, "https://mcp.exa.ai/mcp")
        XCTAssertEqual(initialize.params?["clientInfo"]?["name"], "searchapk")
        XCTAssertEqual(initialize.params?["protocolVersion"], "2025-11-25")
        XCTAssertEqual(initialize.params?["capabilities"], .object([:]))
        XCTAssertEqual(initialize.request.jsonBody?["jsonrpc"], "2.0")
        XCTAssertNil(initialize.header("Mcp-Session-Id"))
        XCTAssertNil(initialize.header("MCP-Protocol-Version"))

        let initialized = server.calls("notifications/initialized")
        XCTAssertEqual(initialized.count, 1)
        XCTAssertNil(initialized[0].request.jsonBody?["id"])
        XCTAssertEqual(server.calls("tools/list").count, 1)
        for rpc in server.received.dropFirst() {
            XCTAssertEqual(rpc.header("Mcp-Session-Id"), "session-1")
            // The server answered initialize with 2025-06-18; later requests use the negotiated version.
            XCTAssertEqual(rpc.header("MCP-Protocol-Version"), "2025-06-18")
        }
        for rpc in server.received {
            XCTAssertEqual(rpc.header("Authorization"), "Bearer token-1")
            XCTAssertEqual(rpc.header("Accept"), "application/json, text/event-stream")
            XCTAssertEqual(rpc.header("Content-Type"), "application/json")
        }
        // Request ids are unique numbers.
        let ids = server.received.compactMap(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testPlainJsonRepliesWorkLikeSse() async throws {
        server.jsonReplies = true
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        let events = try await collect(backend().ask(question))

        guard case let .sources(sources) = events[1] else { return XCTFail() }
        XCTAssertEqual(sources.count, 4)
        if case .related = events.last {} else { XCTFail("\(String(describing: events.last))") }
    }

    func testSseReplyIsPickedByIdAmongOtherEvents() async throws {
        let toolsList = try fixture("ExaMcp/tools_list_oauth.json")
        server.intercept = { rpc in
            guard rpc.method == "tools/list" else { return nil }
            let events = [
                #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#,
                #"{"result":{"tools":[]},"jsonrpc":"2.0","id":999}"#,
                #"{"result":\#(toolsList),"jsonrpc":"2.0","id":\#(rpc.id!)}"#,
            ].map { "event: message\nid: 1\ndata: \($0)\n\n" }.joined()
            return .response(HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], text: ": keep-alive\n\n" + events))
        }
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        let events = try await collect(backend().ask(question))
        if case .related = events.last {} else { XCTFail("\(String(describing: events.last))") }
    }

    func testFollowUpCarriesTheConversationIntoSearchAndAgent() async throws {
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()
        let earlier = Turn(
            id: "t1", query: "Who is the CEO of OpenAI?", mode: .search, focus: .web, createdAt: 0,
            answer: "Sam Altman is the CEO of OpenAI [1]. " + String(repeating: "He co-founded the company in 2015. ", count: 30),
            sources: [Source(url: "https://example.org", title: "Profile")], status: .complete, provider: .exa
        )

        _ = try await collect(backend().ask(AskRequest(query: "How old is he?", history: [earlier], mode: .fast, focus: .news, provider: .exa)))

        let search = try XCTUnwrap(server.toolCalls(McpToolNames.webSearch).first?.arguments)
        XCTAssertEqual(search["query"], "How old is he?", "the objective carries the earlier question")
        XCTAssertEqual(search["numResults"], 6)
        XCTAssertTrue(search["objective"]?.string?.contains("\"Who is the CEO of OpenAI?\"") == true)
        let agent = try XCTUnwrap(server.toolCalls(McpToolNames.agentRun).first?.arguments)
        let query = try XCTUnwrap(agent["query"]?.string)
        XCTAssertTrue(query.hasPrefix("Conversation so far (oldest first):\nUser: Who is the CEO of OpenAI?\nAssistant: Sam Altman is the CEO of OpenAI."), query)
        XCTAssertTrue(query.hasSuffix("…\n\nFollow-up question: How old is he?\n\n" + englishReminder), query)
        XCTAssertEqual(agent["effort"], "minimal")
        let prompt = try XCTUnwrap(agent["systemPrompt"]?.string)
        XCTAssertTrue(prompt.contains("recent reporting"))
        XCTAssertTrue(prompt.contains("Keep it brief"))
        XCTAssertTrue(prompt.contains(englishRule))
        XCTAssertTrue(prompt.contains(englishRelatedRule))
    }

    func testAnotherProvidersTurnsAreSentAsQuestionsOnly() {
        func turn(_ id: String, _ query: String, _ answer: String, _ provider: Provider?) -> Turn {
            Turn(id: id, query: query, mode: .search, focus: .web, createdAt: 0, answer: answer,
                 sources: [Source(url: "https://example.org", title: "SOURCE-\(id)")], related: ["RELATED-\(id)"], provider: provider)
        }
        var request = question
        request.query = "What next?"
        request.history = [
            turn("parallel", "parallel question", "PARALLEL-ANSWER-TEXT", .parallel),
            turn("old", "old question", "UNKNOWN-ANSWER-TEXT", nil),
            turn("exa", "exa question", "exa answer", .exa),
        ]

        XCTAssertEqual(
            McpRequests.agentQuery(request),
            "Conversation so far (oldest first):\nUser: parallel question\nUser: old question\nUser: exa question\n" +
                "Assistant: exa answer\n\nFollow-up question: What next?\n\n" + englishReminder
        )
    }

    func testAgentWithoutSystemPromptStillGetsLanguageRules() async throws {
        server.toolsList = try fixture("ExaMcp/tools_list_oauth.json").replacingOccurrences(of: "\"systemPrompt\":", with: "\"removedPrompt\":")
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        _ = try await collect(backend().ask(question))

        let agent = try XCTUnwrap(server.toolCalls(McpToolNames.agentRun).first?.arguments)
        XCTAssertNil(agent["systemPrompt"])
        XCTAssertTrue(agent["query"]?.string?.hasPrefix(englishRule + " " + englishRelatedRule + "\n\n") == true)
        XCTAssertTrue(agent["query"]?.string?.hasSuffix(englishReminder) == true)
    }

    // MARK: Effort

    func testEffortFollowsModePreferenceWithinTheAdvertisedEnum() {
        let full = ["minimal", "low", "medium", "high", "xhigh", "ultra", "auto"]
        XCTAssertEqual(McpRequests.effort(.fast, allowed: full), "minimal")
        XCTAssertEqual(McpRequests.effort(.search, allowed: full), "low")
        XCTAssertEqual(McpRequests.effort(.pro, allowed: full), "medium")
        XCTAssertEqual(McpRequests.effort(.research, allowed: full), "xhigh")
        // Falls back along the preference list.
        XCTAssertEqual(McpRequests.effort(.fast, allowed: ["low", "medium", "high"]), "low")
        XCTAssertEqual(McpRequests.effort(.research, allowed: ["low", "medium", "high"]), "high")
        // None of them advertised: the server default.
        XCTAssertNil(McpRequests.effort(.pro, allowed: ["auto"]))
        // No enum declared: the first preference.
        XCTAssertEqual(McpRequests.effort(.research, allowed: nil), "xhigh")
    }

    func testResearchModeSendsAnAdvertisedEffortOrNone() async throws {
        server.toolsList = try fixture("ExaMcp/tools_list_oauth.json")
            .replacingOccurrences(of: #"["minimal","low","medium","high","xhigh","ultra","auto"]"#, with: #"["low","medium","high"]"#)
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()
        var request = question
        request.mode = .research

        _ = try await collect(backend().ask(request))

        let agent = try XCTUnwrap(server.toolCalls(McpToolNames.agentRun).first?.arguments)
        XCTAssertEqual(agent["effort"], "high")
        XCTAssertEqual(server.toolCalls(McpToolNames.webSearch).first?.arguments?["numResults"], 12)
    }

    // MARK: Errors

    func testMissingAgentFailsAfterTheSourcesWereShown() async throws {
        server.toolsList = try fixture("ExaMcp/tools_list_keyless.json")
        try scriptSearch()

        var events: [AnswerEvent] = []
        var failure: Error?
        do {
            for try await event in backend().ask(question) { events.append(event) }
        } catch {
            failure = error
        }

        XCTAssertEqual(events.first, .status("Searching the web"))
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(failure as? SearchError, SearchError(.unauthorized, "Exa Agent is not available for this account."))
        XCTAssertTrue(server.toolCalls(McpToolNames.agentRun).isEmpty)
    }

    func testToolErrorResultBecomesSearchError() async throws {
        let invalid = try fixture("ExaMcp/invalid_key_tool_result.json")
        let server = self.server!
        server.onTool(McpToolNames.webSearch) { server.result($0, invalid) }

        let failure = await error { _ = try await collect(self.backend().ask(self.question)) }
        XCTAssertEqual(failure, SearchError(.unauthorized, "Your Exa session expired. Sign in again."))
    }

    func testKeylessRateLimitResultBecomesRateLimited() async throws {
        let limited = #"{"content":[{"type":"text","text":"You've hit Exa's free MCP rate limit."}],"isError":true,"_meta":{"ai.exa/rateLimited":true}}"#
        let server = self.server!
        server.onTool(McpToolNames.advancedSearch) { server.result($0, limited) }

        let failure = await error { _ = try await self.backend().discover(.top) }
        XCTAssertEqual(failure?.kind, .rateLimited)
    }

    func testFailedAgentRunReportsItsReason() async throws {
        try scriptSearch()
        let failed = try fixture("ExaMcp/agent_failed_result.json")
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { server.result($0, failed) }

        let failure = await error { _ = try await collect(self.backend().ask(self.question)) }
        XCTAssertEqual(failure, SearchError(.rateLimited, "Too many Exa Agent runs are active on your account. Wait for one to finish, then try again."))
    }

    func testJsonRpcErrorBecomesSearchError() async throws {
        try scriptSearch()
        let unknown = try fixture("ExaMcp/unknown_tool_error.json")
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { server.error($0, unknown) }

        let failure = await error { _ = try await collect(self.backend().ask(self.question)) }
        XCTAssertEqual(failure, SearchError(.unknown, "Exa couldn't handle the request: Unknown tool: agent_run."))
    }

    func testJsonRpcErrorWithHugeCodeDoesNotCrash() async throws {
        try scriptSearch()
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { server.error($0, #"{"code":1e20,"message":"Upstream error"}"#) }

        let failure = await error { _ = try await collect(self.backend().ask(self.question)) }
        XCTAssertEqual(failure, SearchError(.unknown, "Exa couldn't handle the request: Upstream error."))
    }

    func testUnauthorizedRetriesOnceWithAReplacementToken() async throws {
        let refused = try Self.status401()
        server.intercept = { rpc in rpc.header("Authorization") == "Bearer token-1" ? refused : nil }
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        let events = try await collect(backend().ask(question))

        if case .related = events.last {} else { XCTFail("\(String(describing: events.last))") }
        XCTAssertEqual(auth.rejectedCalls, [.bearer(provider: .exa, accessToken: "token-1")])
        XCTAssertEqual(server.calls("initialize").map { $0.header("Authorization") }, ["Bearer token-1", "Bearer token-2"])
        XCTAssertTrue(server.calls("tools/call").allSatisfy { $0.header("Authorization") == "Bearer token-2" })
    }

    func testUnauthorizedTwiceAsksTheUserToSignInAgain() async throws {
        let refused = try Self.status401()
        server.intercept = { _ in refused }

        let failure = await error { _ = try await self.backend().discover(.tech) }
        XCTAssertEqual(failure, SearchError(.unauthorized, "Your Exa session expired. Sign in again."))
        XCTAssertEqual(server.received.count, 2)
    }

    func testUnauthorizedIsNotRetriedWithTheSameToken() async throws {
        let refused = try Self.status401()
        server.intercept = { _ in refused }
        let credentials = FakeCredentials([.bearer(provider: .exa, accessToken: "only-token")])

        let failure = await error { _ = try await self.backend(credentials: credentials).discover(.tech) }
        XCTAssertEqual(failure?.kind, .unauthorized)
        XCTAssertEqual(server.received.count, 1)
        XCTAssertEqual(credentials.rejectedCalls, [.bearer(provider: .exa, accessToken: "only-token")])
    }

    func testExpiredSessionIsReopenedOnce() async throws {
        let expired = ExpiredOnce()
        server.intercept = { rpc in
            guard rpc.method == "tools/call", rpc.header("Mcp-Session-Id") == "session-1", expired.take() else { return nil }
            return .response(HTTPResponse(status: 404, text: #"{"jsonrpc":"2.0","error":{"code":-32001,"message":"Session not found"},"id":null}"#))
        }
        try scriptSearch()
        try scriptAgentCompletesAfterOnePoll()

        let events = try await collect(backend().ask(question))

        if case .related = events.last {} else { XCTFail() }
        XCTAssertEqual(server.calls("initialize").count, 2)
        XCTAssertEqual(server.toolCalls(McpToolNames.webSearch).last?.header("Mcp-Session-Id"), "session-2")
    }

    func testHttpStatusesMapToUserFacingKinds() async throws {
        for (code, kind) in [(402, SearchError.Kind.outOfCredits), (429, .rateLimited), (503, .server), (403, .unauthorized)] {
            server.intercept = { _ in .response(HTTPResponse(status: code)) }
            let failure = await error { _ = try await self.backend().discover(.top) }
            XCTAssertEqual(failure?.kind, kind, "\(code)")
        }
        server.intercept = { _ in .response(HTTPResponse(status: 400, text: #"{"error":"Bad things\nmore"}"#)) }
        let failure = await error { _ = try await self.backend().discover(.top) }
        XCTAssertEqual(failure, SearchError(.unknown, "Exa couldn't handle the request: Bad things."))
    }

    func testUnreachableServerIsANetworkError() async throws {
        let transport = FakeTransport { _ in throw SearchError(.network, "offline") }
        let backend = ExaMcpBackend(transport: transport, credentials: auth, now: { fixedNow })

        let failure = await error { _ = try await backend.discover(.top) }
        XCTAssertEqual(failure, SearchError(.network, "Couldn't reach Exa. Check your connection and try again."))
    }

    func testWrongCredentialIsRejectedWithoutCallingTheServer() async throws {
        for credential in [Credential.apiKey(provider: .exa, key: "key"), .bearer(provider: .parallel, accessToken: "token")] {
            auth.override = credential
            let failure = await error { _ = try await self.backend().discover(.top) }
            XCTAssertEqual(failure, SearchError(.unauthorized, "Sign in with your Exa account to use this feature."))
            XCTAssertTrue(server.received.isEmpty)
        }
    }

    func testSwitchingAwayFromTheExaAccountDuringAgentRunStopsBeforeTheNextPoll() async throws {
        try scriptSearch()
        let running = try fixture("ExaMcp/agent_running_result.json")
        let completed = try fixture("ExaMcp/agent_completed_result.json")
        let server = self.server!, auth = self.auth!
        server.onTool(McpToolNames.agentRun, { rpc in
            auth.override = .bearer(provider: .parallel, accessToken: "parallel-token")
            return server.result(rpc, running)
        }, { server.result($0, completed) })

        let failure = await error { _ = try await collect(self.backend().ask(self.question)) }
        XCTAssertEqual(failure?.kind, .unauthorized)
        XCTAssertEqual(server.toolCalls(McpToolNames.agentRun).count, 1)
        XCTAssertTrue(server.received.allSatisfy { $0.header("Authorization") == "Bearer token-1" })
    }

    // MARK: Cancellation

    func testStoppingTheAnswerStopsPollingAndSendsCancelledNotification() async throws {
        try scriptSearch()
        let running = try fixture("ExaMcp/agent_running_result.json")
        let server = self.server!
        server.onTool(
            McpToolNames.agentRun,
            { server.result($0, running) },
            { server.result($0, running) },
            // The third call is still waiting on the server when the user stops.
            { _ in .hang }
        )
        let events = EventBox()
        let stream = backend().ask(question)
        let consumer = Task {
            for try await event in stream { events.append(event) }
        }

        try await waitUntil { server.toolCalls(McpToolNames.agentRun).count >= 3 }
        consumer.cancel()
        _ = await consumer.result
        let calls = server.toolCalls(McpToolNames.agentRun).count
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(server.toolCalls(McpToolNames.agentRun).count, calls)
        XCTAssertFalse(events.all.contains { if case .textDelta = $0 { return true }; return false })
        try await assertCancelNotice(for: server.toolCalls(McpToolNames.agentRun)[2])
    }

    func testTheResearchLimitCancelsTheCallInFlightAndTellsTheServer() async throws {
        try scriptSearch()
        let server = self.server!
        server.onTool(McpToolNames.agentRun) { _ in .hang }

        let failure = await error { _ = try await collect(self.backend(researchLimit: 0.3).ask(self.question)) }

        XCTAssertEqual(failure, SearchError(.server, McpErrors.agentTimeout))
        try await assertCancelNotice(for: try XCTUnwrap(server.toolCalls(McpToolNames.agentRun).first))
    }

    /// The client sends `notifications/cancelled` for `call` on the same session.
    private func assertCancelNotice(for call: McpRpc) async throws {
        try await waitUntil { !self.server.calls("notifications/cancelled").isEmpty }
        let notices = server.calls("notifications/cancelled")
        XCTAssertEqual(notices.count, 1)
        let notice = notices[0]
        XCTAssertNil(notice.rawId)
        XCTAssertEqual(notice.params?["requestId"]?.int, call.id)
        XCTAssertEqual(notice.params?["reason"], .string(McpClient.cancelReason))
        XCTAssertEqual(notice.header("Mcp-Session-Id"), call.header("Mcp-Session-Id"))
        XCTAssertEqual(notice.header("Authorization"), call.header("Authorization"))
        XCTAssertEqual(notice.header("MCP-Protocol-Version"), "2025-06-18")
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Discover

    func testDiscoverUsesAdvancedNewsSearchAndReturnsFreshArticlesNewestFirst() async throws {
        let news = try fixture("ExaMcp/advanced_news_result.json")
        let server = self.server!
        server.onTool(McpToolNames.advancedSearch) { server.result($0, news) }

        let items = try await backend().discover(.tech)

        let call = try XCTUnwrap(server.toolCalls(McpToolNames.advancedSearch).first)
        XCTAssertEqual(call.request.url.absoluteString, "https://mcp.exa.ai/mcp?tools=web_search_advanced_exa,web_search_exa")
        XCTAssertEqual(call.request.query["tools"], "web_search_advanced_exa,web_search_exa")
        XCTAssertEqual(call.arguments, [
            "query": "News article about a new development in technology or science",
            "category": "news",
            "startPublishedDate": "2026-12-03",
            "numResults": 30,
            "enableHighlights": true,
            "highlightsMaxCharacters": 300,
            "type": "auto",
        ])
        XCTAssertTrue(server.received.allSatisfy { $0.request.url.query == "tools=web_search_advanced_exa,web_search_exa" })

        // Home and section pages are not stories.
        XCTAssertFalse(items.contains { $0.url == "https://phys.org/" || $0.url == "https://www.theverge.com/tech" })
        // The same BBC story under bbc.com and bbc.co.uk shows once.
        XCTAssertEqual(items.filter { $0.url.contains("cwm2jxd8k15mo") }.count, 1)
        XCTAssertEqual(Set(items.map(\.url)).count, items.count)
        let dates = items.map { McpSearchResults.publishedInstant($0.publishedDate)! }
        XCTAssertEqual(dates, dates.sorted(by: >))
        XCTAssertLessThanOrEqual(items.count, 20)
        let bepi = try XCTUnwrap(items.first { $0.url.contains("d41586-026-03803-8") })
        XCTAssertEqual(bepi.title, "BepiColombo finally reaches Mercury after eight-year odyssey")
        XCTAssertNotNil(bepi.image)
        XCTAssertTrue(bepi.summary?.hasPrefix("After an epic eight-year journey") == true, bepi.summary ?? "nil")
    }

    func testDiscoverFallsBackToDatedWebSearchWithoutAdvancedSearch() async throws {
        server.explicitToolsList = try fixture("ExaMcp/tools_list_keyless.json")
        try scriptSearch()

        let items = try await backend().discover(.sports)

        XCTAssertTrue(server.toolCalls(McpToolNames.advancedSearch).isEmpty)
        let args = try XCTUnwrap(server.toolCalls(McpToolNames.webSearch).first?.arguments)
        XCTAssertEqual(args["query"], "Sports news report on a game result or a major sports story, published December 5, 2026")
        XCTAssertEqual(args["numResults"], 30)
        XCTAssertEqual(args["objective"], "Individual news articles published on or after 2026-12-03; no home pages, section pages or roundups.")
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items.map(\.publishedDate), ["2024-04-19T00:00:00.000Z", "2021-03-22T04:35:52.000Z", nil, nil])
    }

    func testAdvancedSearchTextThatIsNotExaJsonIsAnError() async throws {
        for text in ["<html><body>Sign in to the Wi-Fi</body></html>", #"{"requestId":"r"}"#] {
            server = try McpFakeServer()
            let server = self.server!
            let body: JSON = ["content": [["type": "text", "text": .string(text)]]]
            server.onTool(McpToolNames.advancedSearch) { server.result($0, body.text) }
            let failure = await error { _ = try await self.backend().discover(.top) }
            XCTAssertEqual(failure?.kind, .server, text)
        }
    }

    func testAdvancedSearchWithNoResultsIsAnEmptyFeed() async throws {
        for text in [#"{"requestId":"r","results":[]}"#, "No search results found.\nPlease try a different query or adjust your filters."] {
            server = try McpFakeServer()
            let server = self.server!
            let body: JSON = ["content": [["type": "text", "text": .string(text)]]]
            server.onTool(McpToolNames.advancedSearch) { server.result($0, body.text) }
            let items = try await backend().discover(.top)
            XCTAssertTrue(items.isEmpty)
        }
    }
}

private final class ExpiredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = true

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let was = expired
        expired = false
        return was
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AnswerEvent] = []

    func append(_ event: AnswerEvent) { lock.lock(); events.append(event); lock.unlock() }
    var all: [AnswerEvent] { lock.lock(); defer { lock.unlock() }; return events }
}
