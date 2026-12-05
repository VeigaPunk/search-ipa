import Foundation

/// A tool from `tools/list`, with just enough of its input schema to adapt the arguments we send.
struct McpTool: Sendable, Equatable {
    let name: String
    let inputSchema: JSON?

    private var properties: [String: JSON]? { inputSchema?["properties"]?.object }

    func accepts(_ argument: String) -> Bool { properties?[argument] != nil }

    /// The `enum` the schema declares for `argument`, or nil when it declares none.
    func allowedValues(_ argument: String) -> [String]? {
        properties?[argument]?["enum"]?.array?.compactMap(\.string)
    }
}

/// A `tools/call` result: its text blocks joined, plus `structuredContent` and `_meta` when present.
struct McpToolResult: Sendable, Equatable {
    let text: String
    let structured: JSON?
    let isError: Bool
    let meta: JSON?
}

/// Supplies the bearer token for one request. `rejected` is the token the server just refused with
/// a 401, so it can be replaced.
typealias McpAccessTokens = @Sendable (_ rejected: String?) async throws -> String

/// Minimal MCP client for Exa's streamable-HTTP endpoint: JSON-RPC over POST, replies as
/// `application/json` or as an SSE stream (`data:` events, possibly several, with progress
/// notifications ahead of the reply).
///
/// One session per access token: a different token (new sign-in or refresh) opens a new session, an
/// expired session is reopened once, and an HTTP 401 retries once with the token that replaces the
/// refused one (only when it differs). A request abandoned by its caller is reported to the server
/// with `notifications/cancelled`.
final class McpClient: @unchecked Sendable {
    static let protocolVersion = "2025-11-25"
    static let clientName = "searchapk"
    static let clientVersion = "0.5.0"
    static let cancelReason = "The user stopped the answer or it ran out of time."
    static let cancelNoticeTimeout: UInt64 = 10_000_000_000

    private let transport: HTTPTransport
    private let endpoint: URL
    private let tokens: McpAccessTokens
    private let sessions = McpSessionStore()
    private let lock = NSLock()
    private var lastId: Int = 0

    init(transport: HTTPTransport, endpoint: URL, tokens: @escaping McpAccessTokens) {
        self.transport = transport
        self.endpoint = endpoint
        self.tokens = tokens
    }

    final class Session: @unchecked Sendable {
        let token: String
        let id: String?
        let protocolVersion: String
        private let lock = NSLock()
        private var cachedTools: [String: McpTool]?

        init(token: String, id: String?, protocolVersion: String) {
            self.token = token
            self.id = id
            self.protocolVersion = protocolVersion
        }

        var tools: [String: McpTool]? {
            get { lock.lock(); defer { lock.unlock() }; return cachedTools }
            set { lock.lock(); cachedTools = newValue; lock.unlock() }
        }
    }

    /// A non-2xx HTTP status; mapped to `SearchError` once retries are exhausted.
    struct HTTPStatusError: Error {
        let code: Int
        let detail: String?
        let sessionExpired: Bool
    }

    private struct Reply {
        let sessionId: String?
        let message: JSON?
    }

    private func nextId() -> Int {
        lock.lock()
        defer { lock.unlock() }
        lastId += 1
        return lastId
    }

    // MARK: API

    /// Tools the server offers to this token, fetched once per session.
    func tools() async throws -> [String: McpTool] {
        try await withSession { session in
            if let tools = session.tools { return tools }
            let tools = try await self.listTools(session)
            session.tools = tools
            return tools
        }
    }

    /// Calls `name`. A result flagged `isError` throws `SearchError`. With `onProgress`, the call
    /// carries a progress token and each `notifications/progress` message is passed on as it arrives.
    func callTool(
        _ name: String,
        arguments: JSON,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> McpToolResult {
        try await withSession { session in
            var params: [String: JSON] = ["name": .string(name), "arguments": arguments]
            if onProgress != nil {
                params["_meta"] = ["progressToken": .string("searchapk-\(self.nextId())")]
            }
            let result = try await self.request(session, method: "tools/call", params: .object(params), onProgress: onProgress)
            let tool = McpClient.toolResult(result)
            if tool.isError { throw McpErrors.tool(name, tool) }
            return tool
        }
    }

    // MARK: Sessions

    private func withSession<T>(_ block: @Sendable (Session) async throws -> T) async throws -> T {
        var token = try await tokens(nil)
        var refreshed = false
        var reopened = false
        while true {
            do {
                let current = token
                let session = try await sessions.session(for: current) { try await self.open(current) }
                return try await block(session)
            } catch let error as HTTPStatusError {
                if error.code == 401 && !refreshed {
                    refreshed = true
                    await sessions.drop(token)
                    let replacement = try await tokens(token)
                    if replacement == token { throw McpErrors.http(error.code, error.detail) }
                    token = replacement
                } else if error.sessionExpired && !reopened {
                    reopened = true
                    await sessions.drop(token)
                    token = try await tokens(nil)
                } else {
                    throw McpErrors.http(error.code, error.detail)
                }
            }
        }
    }

    private func open(_ token: String) async throws -> Session {
        let id = nextId()
        let params: JSON = [
            "protocolVersion": .string(McpClient.protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": ["name": .string(McpClient.clientName), "version": .string(McpClient.clientVersion)],
        ]
        let reply = try await post(token: token, sessionId: nil, protocolVersion: nil,
                                   body: rpc(id, "initialize", params), expectId: id, onProgress: nil)
        let result = try McpClient.resultOf(reply.message)
        let session = Session(token: token, id: reply.sessionId,
                              protocolVersion: result["protocolVersion"]?.string ?? McpClient.protocolVersion)
        let initialized: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        _ = try await post(token: token, sessionId: session.id, protocolVersion: session.protocolVersion,
                           body: initialized, expectId: nil, onProgress: nil)
        return session
    }

    private func listTools(_ session: Session) async throws -> [String: McpTool] {
        var tools: [String: McpTool] = [:]
        var cursor: String?
        var cursors = Set<String>()
        repeat {
            let params: JSON? = cursor.map { ["cursor": .string($0)] }
            let result = try await request(session, method: "tools/list", params: params, onProgress: nil)
            for element in result["tools"]?.array ?? [] {
                guard let name = element["name"]?.string else { continue }
                tools[name] = McpTool(name: name, inputSchema: element["inputSchema"]?.object.map(JSON.object))
            }
            // A blank or already-seen cursor would page for ever; what has been listed so far is the list.
            if let next = result["nextCursor"]?.string, !next.isEmpty, cursors.insert(next).inserted {
                cursor = next
            } else {
                cursor = nil
            }
        } while cursor != nil
        return tools
    }

    // MARK: Requests

    private func request(
        _ session: Session,
        method: String,
        params: JSON?,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> JSON {
        let id = nextId()
        // A request cancelled before it went out is not reported.
        try Task.checkCancellation()
        let reply: Reply
        do {
            reply = try await post(token: session.token, sessionId: session.id, protocolVersion: session.protocolVersion,
                                   body: rpc(id, method, params), expectId: id, onProgress: onProgress)
        } catch {
            // Only a request that went out and is still unanswered.
            if error is CancellationError || Task.isCancelled { notifyCancelled(session, id: id) }
            throw error
        }
        return try McpClient.resultOf(reply.message)
    }

    /// Tells the server that request `id` is abandoned. On Streamable HTTP a closed connection is not a
    /// cancellation; `notifications/cancelled` is (MCP 2025-11-25, basic/utilities/cancellation).
    /// Best effort: sent after the caller has stopped, bounded by `cancelNoticeTimeout`; a failure
    /// is dropped.
    private func notifyCancelled(_ session: Session, id: Int) {
        let notice: JSON = [
            "jsonrpc": "2.0",
            "method": "notifications/cancelled",
            "params": ["requestId": .number(Double(id)), "reason": .string(McpClient.cancelReason)],
        ]
        Task.detached { [self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try? await self.post(token: session.token, sessionId: session.id,
                                             protocolVersion: session.protocolVersion,
                                             body: notice, expectId: nil, onProgress: nil)
                }
                group.addTask { try? await Task.sleep(nanoseconds: McpClient.cancelNoticeTimeout) }
                await group.next()
                group.cancelAll()
            }
        }
    }

    private func rpc(_ id: Int, _ method: String, _ params: JSON?) -> JSON {
        var body: [String: JSON] = ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method)]
        if let params { body["params"] = params }
        return .object(body)
    }

    private static func resultOf(_ message: JSON?) throws -> JSON {
        if let error = message?["error"], error.object != nil {
            throw McpErrors.rpc(error["code"]?.int, error["message"]?.string)
        }
        guard let result = message?["result"], result.object != nil else { throw McpErrors.unreadable() }
        return result
    }

    private func post(
        token: String,
        sessionId: String?,
        protocolVersion: String?,
        body: JSON,
        expectId: Int?,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> Reply {
        var headers = [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer \(token)",
        ]
        if let sessionId { headers["Mcp-Session-Id"] = sessionId }
        if let protocolVersion { headers["MCP-Protocol-Version"] = protocolVersion }
        let request = HTTPRequest(method: "POST", url: endpoint, headers: headers, body: body.data())
        do {
            guard let expectId else {
                // A notification: only the status matters.
                let response = try await transport.send(request)
                if !response.isSuccess { throw McpClient.statusError(response.status, response.text, sessionId: sessionId) }
                return Reply(sessionId: response.header("Mcp-Session-Id") ?? sessionId, message: nil)
            }
            let response = try await transport.stream(request)
            if !response.isSuccess {
                let text = (try? await response.collectText()) ?? ""
                throw McpClient.statusError(response.status, text, sessionId: sessionId)
            }
            let newSessionId = response.header("Mcp-Session-Id") ?? sessionId
            let message: JSON?
            if response.header("Content-Type")?.lowercased().contains("event-stream") == true {
                message = try await McpClient.readEvents(response.lines, expectId: expectId, onProgress: onProgress)
            } else {
                guard let parsed = JSON.parse(try await response.collectText()) else { throw McpErrors.unreadable() }
                message = McpClient.match(parsed, expectId: expectId, onProgress: onProgress)
            }
            if Task.isCancelled { throw CancellationError() }
            guard let message else { throw McpErrors.endedEarly() }
            return Reply(sessionId: newSessionId, message: message)
        } catch let error as SearchError where error.kind == .network {
            if Task.isCancelled { throw CancellationError() }
            throw McpErrors.network()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private static func statusError(_ code: Int, _ body: String, sessionId: String?) -> HTTPStatusError {
        let detail = errorDetail(body)
        let expired = sessionId != nil &&
            (code == 404 || (code == 400 && detail?.range(of: "session", options: .caseInsensitive) != nil))
        return HTTPStatusError(code: code, detail: detail, sessionExpired: expired)
    }

    /// Reads SSE events until the reply to `expectId` arrives; nil when the stream ends first.
    private static func readEvents(
        _ lines: AsyncThrowingStream<String, Error>,
        expectId: Int,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> JSON? {
        var decoder = SSEDecoder()
        func handle(_ event: SSEEvent) throws -> JSON? {
            guard let parsed = JSON.parse(event.data) else { throw McpErrors.unreadable() }
            return match(parsed, expectId: expectId, onProgress: onProgress)
        }
        for try await line in lines {
            if let event = decoder.feed(line), let reply = try handle(event) { return reply }
        }
        if let event = decoder.finish(), let reply = try handle(event) { return reply }
        return nil
    }

    /// The reply to `expectId` within `element` (a message or a batch); progress notifications go to `onProgress`.
    private static func match(_ element: JSON, expectId: Int, onProgress: (@Sendable (String) -> Void)?) -> JSON? {
        let messages = element.array?.filter { $0.object != nil } ?? (element.object != nil ? [element] : [])
        for message in messages {
            let id = message["id"]
            let matches = id?.double.map { $0 == Double(expectId) } ?? (id?.string == String(expectId))
            if matches && (message["result"] != nil || message["error"] != nil) { return message }
            if message["method"]?.string == "notifications/progress",
               let text = message["params"]?["message"]?.string {
                onProgress?(text)
            }
        }
        return nil
    }

    private static func errorDetail(_ body: String) -> String? {
        let parsed = JSON.parse(body)
        if let message = parsed?["error"]?["message"]?.string { return message }
        if let message = parsed?["error"]?.string { return message }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("<") ? nil : body
    }

    private static func toolResult(_ result: JSON) -> McpToolResult {
        let text = (result["content"]?.array ?? [])
            .compactMap { block -> String? in block["type"]?.string == "text" ? block["text"]?.string : nil }
            .joined(separator: "\n")
        return McpToolResult(
            text: text,
            structured: result["structuredContent"].flatMap { $0.object != nil ? $0 : nil },
            isError: result["isError"]?.bool == true,
            meta: result["_meta"].flatMap { $0.object != nil ? $0 : nil }
        )
    }
}

/// The open session per token; concurrent callers with the same token share one `initialize`.
actor McpSessionStore {
    private var current: McpClient.Session?
    private var opening: (token: String, task: Task<McpClient.Session, Error>)?

    func session(for token: String, open: @escaping @Sendable () async throws -> McpClient.Session) async throws -> McpClient.Session {
        if let current, current.token == token { return current }
        if let opening, opening.token == token { return try await opening.task.value }
        let task = Task { try await open() }
        opening = (token, task)
        do {
            let session = try await task.value
            if opening?.token == token { opening = nil }
            current = session
            return session
        } catch {
            if opening?.token == token { opening = nil }
            throw error
        }
    }

    func drop(_ token: String) {
        if current?.token == token { current = nil }
    }
}
