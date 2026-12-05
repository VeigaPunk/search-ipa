import Foundation
import XCTest
@testable import SearchCore

/// One JSON-RPC message the fake server received.
struct McpRpc: Sendable {
    let method: String
    let id: Int?
    /// The raw JSON id, to check its type.
    let rawId: JSON?
    let params: JSON?
    let request: HTTPRequest

    var toolName: String? { params?["name"]?.string }
    var arguments: JSON? { params?["arguments"] }
    func header(_ name: String) -> String? { request.header(name) }
}

/// What the fake server does with one request.
enum McpReply: Sendable {
    case response(HTTPResponse)
    /// Holds the request open until the caller cancels it (a transport throws `CancellationError`).
    case hang
}

/// Exa MCP server stand-in (port of the Android `FakeMcpServer`): answers `initialize`, the
/// `notifications/initialized` and `notifications/cancelled` notifications and `tools/list` like the
/// real server and scripts `tools/call` per tool. Replies are SSE (`event: message`) like
/// mcp.exa.ai, or plain JSON when `jsonReplies` is set.
final class McpFakeServer: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _received: [McpRpc] = []
    private var sessionCounter = 0
    private var toolReplies: [String: [@Sendable (McpRpc) -> McpReply]] = [:]
    private var _intercept: (@Sendable (McpRpc) -> McpReply?)?
    private var _jsonReplies = false
    private var _toolsList: String
    private var _explicitToolsList: String

    init() throws {
        _toolsList = try fixture("ExaMcp/tools_list_oauth.json")
        _explicitToolsList = try fixture("ExaMcp/tools_list_advanced.json")
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var received: [McpRpc] { locked { _received } }
    var jsonReplies: Bool {
        get { locked { _jsonReplies } }
        set { locked { _jsonReplies = newValue } }
    }
    var toolsList: String {
        get { locked { _toolsList } }
        set { locked { _toolsList = newValue } }
    }
    /// Tool list for a session opened with an explicit `?tools=` list (Discover).
    var explicitToolsList: String {
        get { locked { _explicitToolsList } }
        set { locked { _explicitToolsList = newValue } }
    }
    /// Runs before the default handling; return a reply to override it.
    var intercept: (@Sendable (McpRpc) -> McpReply?)? {
        get { locked { _intercept } }
        set { locked { _intercept = newValue } }
    }

    /// Queues replies for `tool`; the last one repeats once the others are used.
    func onTool(_ tool: String, _ replies: (@Sendable (McpRpc) -> McpReply)...) {
        locked { toolReplies[tool, default: []].append(contentsOf: replies) }
    }

    func calls(_ method: String) -> [McpRpc] { received.filter { $0.method == method } }
    func toolCalls(_ tool: String) -> [McpRpc] { received.filter { $0.method == "tools/call" && $0.toolName == tool } }

    // MARK: HTTPTransport

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        switch handle(request) {
        case let .response(response): return response
        case .hang:
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw SearchError(.network, "timed out")
        }
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        try Task.checkCancellation()
        let response: HTTPResponse
        switch handle(request) {
        case let .response(r): response = r
        case .hang:
            try await Task.sleep(nanoseconds: 30_000_000_000)
            throw SearchError(.network, "timed out")
        }
        var lines = response.text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
        return HTTPStreamResponse(status: response.status, headers: response.headers, lines: stream)
    }

    private func handle(_ request: HTTPRequest) -> McpReply {
        let body = request.jsonBody
        let rawId = body?["id"]
        let rpc = McpRpc(
            method: body?["method"]?.string ?? "",
            id: rawId?.int ?? rawId?.string.flatMap { Int($0) },
            rawId: rawId,
            params: body?["params"],
            request: request
        )
        let intercept = locked { () -> (@Sendable (McpRpc) -> McpReply?)? in
            _received.append(rpc)
            return _intercept
        }
        if let reply = intercept?(rpc) { return reply }
        return reply(rpc)
    }

    private func reply(_ rpc: McpRpc) -> McpReply {
        switch rpc.method {
        case "initialize":
            let initialize = (try? fixture("ExaMcp/initialize.sse")) ?? ""
            let data = initialize.components(separatedBy: "\n").first { $0.hasPrefix("data: ") }!.dropFirst(6)
            let result = JSON.parse(String(data))!["result"]!.text
            let session = locked { () -> Int in
                sessionCounter += 1
                return sessionCounter
            }
            guard case var .response(response) = self.result(rpc, result) else { fatalError() }
            response.headers["mcp-session-id"] = "session-\(session)"
            return .response(response)
        case "notifications/initialized", "notifications/cancelled":
            return .response(HTTPResponse(status: 202))
        case "tools/list":
            let explicit = rpc.request.url.query?.contains("tools=") == true
            return result(rpc, explicit ? explicitToolsList : toolsList)
        case "tools/call":
            let next = locked { () -> (@Sendable (McpRpc) -> McpReply)? in
                guard let name = rpc.toolName, var queue = toolReplies[name], !queue.isEmpty else { return nil }
                let first = queue.count > 1 ? queue.removeFirst() : queue[0]
                toolReplies[name] = queue
                return first
            }
            return next?(rpc) ?? .response(HTTPResponse(status: 500, text: "no script for \(rpc.toolName ?? "")"))
        default:
            return .response(HTTPResponse(status: 400, text: "unexpected method '\(rpc.method)'"))
        }
    }

    /// A JSON-RPC reply to `rpc` carrying `resultJson`, preceded by `notifications` on SSE.
    func result(_ rpc: McpRpc, _ resultJson: String, notifications: [String] = []) -> McpReply {
        message(rpc, #"{"result":\#(resultJson),"jsonrpc":"2.0","id":\#(rpc.id.map(String.init) ?? "null")}"#, notifications)
    }

    func error(_ rpc: McpRpc, _ errorJson: String) -> McpReply {
        message(rpc, #"{"jsonrpc":"2.0","error":\#(errorJson),"id":\#(rpc.id.map(String.init) ?? "null")}"#, [])
    }

    private func message(_ rpc: McpRpc, _ message: String, _ notifications: [String]) -> McpReply {
        if jsonReplies {
            return .response(HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], text: message))
        }
        let events = (notifications + [message]).map { "event: message\ndata: \($0)\n\n" }.joined()
        return .response(HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"], text: events))
    }
}

/// Exa credentials whose forced replacement hands out the next token, like the Android `FakeAuth`.
final class McpFakeAuth: CredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    private let tokens: [String]
    private var index = 0
    private var _override: Credential?
    private(set) var rejectedCalls: [Credential] = []

    init(tokens: [String] = ["token-1", "token-2"]) { self.tokens = tokens }

    /// Replaces Exa's credential, to give the backend one of the wrong kind.
    var override: Credential? {
        get { lock.lock(); defer { lock.unlock() }; return _override }
        set { lock.lock(); _override = newValue; lock.unlock() }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func credential(forceRefresh: Bool) async throws -> Credential { try await credential(for: .exa, forceRefresh: forceRefresh) }

    func credential(for provider: Provider, forceRefresh: Bool) async throws -> Credential {
        locked {
            if provider != .exa { return .apiKey(provider: provider, key: "other-key") }
            if let override = _override { return override }
            if forceRefresh { index = min(index + 1, tokens.count - 1) }
            return .bearer(provider: .exa, accessToken: tokens[index])
        }
    }

    func credential(rejected: Credential) async throws -> Credential {
        locked {
            rejectedCalls.append(rejected)
            let stored: Credential = _override ?? .bearer(provider: .exa, accessToken: tokens[index])
            // Refreshes only while `rejected` is still the stored credential.
            if stored == rejected, _override == nil { index = min(index + 1, tokens.count - 1) }
            return _override ?? .bearer(provider: .exa, accessToken: tokens[index])
        }
    }
}
