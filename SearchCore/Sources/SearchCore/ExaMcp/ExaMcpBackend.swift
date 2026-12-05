import Foundation

/// Exa backend for users signed in with an Exa account: Exa's MCP server at `https://mcp.exa.ai/mcp`
/// with the account's OAuth token.
///
/// An answer runs `web_search_exa` first so sources show within a second or two, then `agent_run` to
/// write the answer (waiting on a long run with `runId`), which also returns the cited sources and
/// three follow-up questions through an `outputSchema`.
public final class ExaMcpBackend: SearchBackend, @unchecked Sendable {
    public static let defaultEndpoint = "https://mcp.exa.ai/mcp"

    private let now: @Sendable () -> Date
    private let statusInterval: TimeInterval
    private let pollInterval: TimeInterval
    /// How long one answer may wait on its Agent run before it fails instead of polling for ever.
    private let researchLimit: TimeInterval

    /// Default tool set: the search tools plus agent_run when the account has it.
    private let answers: McpClient
    /// An explicit tool list adds the opt-in advanced search, which has news filters.
    private let news: McpClient

    public convenience init(transport: HTTPTransport, credentials: CredentialSource, now: @escaping @Sendable () -> Date) {
        self.init(transport: transport, credentials: credentials, now: now, endpoint: ExaMcpBackend.defaultEndpoint)
    }

    init(
        transport: HTTPTransport,
        credentials: CredentialSource,
        now: @escaping @Sendable () -> Date,
        endpoint: String,
        statusInterval: TimeInterval = 5,
        pollInterval: TimeInterval = 1,
        researchLimit: TimeInterval = 30 * 60
    ) {
        self.now = now
        self.statusInterval = statusInterval
        self.pollInterval = pollInterval
        self.researchLimit = researchLimit
        let tokens = ExaMcpBackend.bearerTokens(credentials)
        answers = McpClient(transport: transport, endpoint: URL(string: endpoint)!, tokens: tokens)
        let tools = "\(McpToolNames.advancedSearch),\(McpToolNames.webSearch)"
        news = McpClient(transport: transport, endpoint: URL(string: "\(endpoint)?tools=\(tools)")!, tokens: tokens)
    }

    /// The Exa account's OAuth access token, active or not; an Exa API-key session cannot use this backend.
    static func bearerTokens(_ credentials: CredentialSource) -> McpAccessTokens {
        { rejected in
            let credential: Credential
            if let rejected {
                credential = try await credentials.credential(rejected: .bearer(provider: .exa, accessToken: rejected))
            } else {
                credential = try await credentials.credential(for: .exa, forceRefresh: false)
            }
            guard case let .bearer(.exa, token) = credential else {
                throw SearchError(.unauthorized, "Sign in with your Exa account to use this feature.")
            }
            return token
        }
    }

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        answerStream { [self] emit in
            try await presentable {
                emit(.status("Searching the web"))
                let tools = try await answers.tools()
                let search = try await answers.callTool(
                    McpToolNames.webSearch,
                    arguments: McpRequests.webSearch(request, search: tools[McpToolNames.webSearch])
                )
                let found = McpSearchResults.parseWebSearch(search.text)
                if !found.isEmpty { emit(.sources(found)) }

                guard let agent = tools[McpToolNames.agentRun] else {
                    throw SearchError(.unauthorized, "Exa Agent is not available for this account.")
                }
                let opening = found.isEmpty ? "Researching…" : "Reading \(McpResearchProgress.sources(found.count))"
                emit(.status(opening))
                let outcome = try await research(request, agent: agent, opening: opening, emit: emit)

                // Always, even empty: the answer's [n] markers refer to the run's sources, never to the early search list.
                emit(.sources(withSearchDetails(outcome.sources, found: found)))
                for block in mcpAnswerBlocks(outcome.answer) { emit(.textDelta(block)) }
                if !outcome.related.isEmpty { emit(.related(outcome.related)) }
            }
        }
    }

    /// Starts the Agent run and waits on it, keeping the status line moving until it completes.
    ///
    /// Stopping the answer, or reaching `researchLimit`, cancels the `agent_run` call in flight, and
    /// `McpClient` reports it with `notifications/cancelled`. The MCP server offers no way to cancel
    /// the run itself, so the run may go on (and bill) on Exa's side.
    private func research(
        _ request: AskRequest,
        agent: McpTool,
        opening: String,
        emit: @escaping @Sendable (AnswerEvent) -> Void
    ) async throws -> McpAgentAnswer {
        let started = ProcessInfo.processInfo.systemUptime
        let progress = McpResearchProgress(opening: opening) { ProcessInfo.processInfo.systemUptime - started }
        let onProgress: @Sendable (String) -> Void = { message in
            if let line = progress.update(message) { emit(.status(line)) }
        }
        let statusNanos = ExaMcpBackend.nanos(statusInterval)
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: statusNanos)
                if Task.isCancelled { break }
                if let line = progress.next() { emit(.status(line)) }
            }
        }
        defer { ticker.cancel() }

        let answers = self.answers
        let pollNanos = ExaMcpBackend.nanos(pollInterval)
        let limitNanos = ExaMcpBackend.nanos(researchLimit)
        // A run the server keeps reporting as running must not hold the turn (and the network) open for ever.
        return try await withThrowingTaskGroup(of: McpAgentAnswer?.self) { group in
            group.addTask {
                var outcome = try McpAgentOutcome.parse(try await answers.callTool(
                    McpToolNames.agentRun, arguments: McpRequests.agentRun(request, agent: agent), onProgress: onProgress
                ))
                while case let .running(runId) = outcome {
                    try await Task.sleep(nanoseconds: pollNanos)
                    outcome = try McpAgentOutcome.parse(try await answers.callTool(
                        McpToolNames.agentRun, arguments: McpRequests.agentResume(runId), onProgress: onProgress
                    ))
                }
                guard case let .completed(answer) = outcome else { throw McpErrors.unreadable() }
                return answer
            }
            group.addTask {
                try await Task.sleep(nanoseconds: limitNanos)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let answer = first else {
                throw SearchError(.server, McpErrors.agentTimeout)
            }
            return answer
        }
    }

    /// The Agent's citations, with favicon, image, date, author and snippet from the matching search result.
    private func withSearchDetails(_ cited: [Source], found: [Source]) -> [Source] {
        var byUrl: [String: Source] = [:]
        for source in found { byUrl[McpSearchResults.normalizeUrl(source.url)] = source }
        return cited.map { source in
            guard var match = byUrl[McpSearchResults.normalizeUrl(source.url)] else { return source }
            match.url = source.url
            if source.title != source.domain { match.title = source.title }
            return match
        }
    }

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] {
        try await presentable {
            let today = now()
            let tools = try await news.tools()
            let items: [DiscoverItem]
            if tools[McpToolNames.advancedSearch] != nil {
                let result = try await news.callTool(McpToolNames.advancedSearch,
                                                     arguments: McpRequests.discoverAdvanced(topic, today: today))
                items = try McpSearchResults.parseAdvanced(result.text)
            } else {
                let result = try await news.callTool(
                    McpToolNames.webSearch,
                    arguments: McpRequests.discoverWebSearch(topic, today: today, search: tools[McpToolNames.webSearch])
                )
                items = McpSearchResults.parseWebSearch(result.text).map {
                    DiscoverItem(title: $0.title, url: $0.url, summary: $0.snippet, image: $0.image,
                                 favicon: $0.favicon, publishedDate: $0.publishedDate)
                }
            }
            return McpSearchResults.discoverFeed(items)
        }
    }

    /// Keeps the contract that only `SearchError` (or cancellation) leaves this backend.
    private func presentable<T>(_ block: () async throws -> T) async throws -> T {
        do {
            return try await block()
        } catch let error as SearchError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw SearchError(.unknown, McpErrors.unexpected)
        }
    }

    private static func nanos(_ seconds: TimeInterval) -> UInt64 { UInt64(max(0, seconds) * 1_000_000_000) }
}
