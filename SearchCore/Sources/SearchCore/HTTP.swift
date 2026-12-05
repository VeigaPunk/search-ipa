import Foundation

/// A provider request. Bodies are bytes; JSON bodies are built with `JSON`.
public struct HTTPRequest: Equatable, Sendable {
    public var method: String
    public var url: URL
    /// Header names as sent; look-ups through `header(_:)` ignore case.
    public var headers: [String: String]
    public var body: Data?

    public init(method: String = "GET", url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The body parsed as JSON; nil when there is none or it is not JSON.
    public var jsonBody: JSON? { body.flatMap { try? JSON(data: $0) } }

    /// Query items of `url`, by name (the last value wins).
    public var query: [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var out: [String: String] = [:]
        for item in items { out[item.name] = item.value ?? "" }
        return out
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public var status: Int
    /// Header names lower-cased.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.body = body
    }

    public init(status: Int, headers: [String: String] = [:], text: String) {
        self.init(status: status, headers: headers, body: Data(text.utf8))
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public var text: String { String(decoding: body, as: UTF8.self) }
    public var json: JSON? { try? JSON(data: body) }
    public var isSuccess: Bool { (200..<300).contains(status) }
    public var isRedirect: Bool { (300..<400).contains(status) }
}

/// A response whose body is read line by line as it arrives (for SSE).
public struct HTTPStreamResponse: Sendable {
    public var status: Int
    /// Header names lower-cased.
    public var headers: [String: String]
    /// Body lines without their terminators ("\n" or "\r\n"), in order; an empty string is an empty line.
    public var lines: AsyncThrowingStream<String, Error>

    public init(status: Int, headers: [String: String] = [:], lines: AsyncThrowingStream<String, Error>) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.lines = lines
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
    public var isSuccess: Bool { (200..<300).contains(status) }

    /// The rest of the body joined with "\n" (for error responses and non-streamed bodies).
    public func collectText() async throws -> String {
        var out: [String] = []
        for try await line in lines { out.append(line) }
        return out.joined(separator: "\n")
    }
}

/// Sends provider requests. Contract for every implementation:
/// - Redirects are never followed: a 3xx comes back as the response, so a credential cannot be
///   carried to another host.
/// - Connectivity failures (no route, DNS, TLS, timeout) throw `SearchError(.network, …)`.
/// - Task cancellation throws `CancellationError` and cancels the network work.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse
}

/// Splits a body that arrives in chunks of any size into lines for `HTTPStreamResponse.lines`:
/// each "\n" ends a line and one "\r" before it is dropped ("\r\n"); an empty line comes out as "".
/// A line is decoded as UTF-8 once it is complete, so a character split across chunks stays whole.
public struct LineSplitter: Sendable {
    /// The start of a line whose end has not arrived yet.
    private var pending: [UInt8] = []

    public init() {}

    public mutating func append(_ chunk: Data, _ emit: (String) -> Void) {
        chunk.withUnsafeBytes { append($0, emit) }
    }

    public mutating func append(_ chunk: UnsafeRawBufferPointer, _ emit: (String) -> Void) {
        var start = 0
        while let newline = chunk[start...].firstIndex(of: UInt8(ascii: "\n")) {
            if pending.isEmpty {
                var end = newline
                if end > start && chunk[end - 1] == UInt8(ascii: "\r") { end -= 1 }
                emit(String(decoding: UnsafeRawBufferPointer(rebasing: chunk[start..<end]), as: UTF8.self))
            } else {
                pending.append(contentsOf: chunk[start..<newline])
                emit(takePending())
            }
            start = newline + 1
        }
        if start < chunk.count { pending.append(contentsOf: chunk[start...]) }
    }

    /// The last line when the body did not end with a line break.
    public mutating func finish() -> String? {
        pending.isEmpty ? nil : takePending()
    }

    private mutating func takePending() -> String {
        if pending.last == UInt8(ascii: "\r") { pending.removeLast() }
        let line = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: true)
        return line
    }
}

/// When a transport sends a request again after a transient failure. Only `GET` and `HEAD`
/// requests (idempotent, bodiless: key checks, OAuth metadata, Brave news) are retried; any other
/// method, and every stream, is sent once. A transient failure is a connection-level error the
/// transport recognises, or a 502, 503 or 504 answer. Attempts are bounded (`maxAttempts` in all)
/// and spaced by `baseDelay`, then twice that, and so on; cancellation ends the wait at once.
public struct RetryPolicy: Sendable {
    public var maxAttempts: Int
    public var baseDelay: TimeInterval

    public init(maxAttempts: Int = 3, baseDelay: TimeInterval = 0.5) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
    }

    public static let transientStatuses: Set<Int> = [502, 503, 504]

    public func retries(_ request: HTTPRequest) -> Bool {
        let method = request.method.uppercased()
        return method == "GET" || method == "HEAD"
    }

    /// The wait before attempt `attempt` (2, 3, …).
    public func delay(before attempt: Int) -> TimeInterval {
        baseDelay * Double(1 << max(0, attempt - 2))
    }

    /// Runs `send` for `request` until it succeeds, fails for good, or the attempts run out; the
    /// last answer or error is the result. `isTransient` tells which errors are worth another try.
    public func run(
        _ request: HTTPRequest,
        isTransient: (Error) -> Bool,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        send: () async throws -> HTTPResponse
    ) async throws -> HTTPResponse {
        let attempts = retries(request) ? max(1, maxAttempts) : 1
        var attempt = 1
        while true {
            do {
                let response = try await send()
                if attempt >= attempts || !Self.transientStatuses.contains(response.status) { return response }
            } catch {
                if attempt >= attempts || error is CancellationError || Task.isCancelled || !isTransient(error) { throw error }
            }
            attempt += 1
            try await sleep(delay(before: attempt))
        }
    }
}

/// One server-sent event.
public struct SSEEvent: Equatable, Sendable {
    public var event: String?
    public var data: String
    public var id: String?

    public init(event: String? = nil, data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Incremental SSE decoder (WHATWG rules: `data:` lines join with "\n", a blank line dispatches,
/// `:` lines are comments, one leading space after the colon is dropped).
public struct SSEDecoder: Sendable {
    private var event: String?
    private var id: String?
    private var data: [String] = []
    private var hasData = false

    public init() {}

    /// Feeds one line; returns an event when the line completes one.
    public mutating func feed(_ line: String) -> SSEEvent? {
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "data":
            data.append(String(value))
            hasData = true
        case "event":
            event = String(value)
        case "id":
            id = String(value)
        default:
            break
        }
        return nil
    }

    /// Flushes an event left without its terminating blank line at end of stream.
    public mutating func finish() -> SSEEvent? { dispatch() }

    private mutating func dispatch() -> SSEEvent? {
        defer {
            event = nil
            data = []
            hasData = false
        }
        guard hasData else { return nil }
        return SSEEvent(event: event, data: data.joined(separator: "\n"), id: id)
    }
}

extension AsyncThrowingStream where Element == String, Failure == Error {
    /// Server-sent events decoded from these lines.
    public func sseEvents() -> AsyncThrowingStream<SSEEvent, Error> {
        let lines = self
        return AsyncThrowingStream<SSEEvent, Error> { continuation in
            let task = Task {
                var decoder = SSEDecoder()
                do {
                    for try await line in lines {
                        if let event = decoder.feed(line) { continuation.yield(event) }
                    }
                    if let event = decoder.finish() { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Builds an `AsyncThrowingStream` from an async producer, cancelling the producer when the consumer
/// stops (the Swift counterpart of a cold `flow { }`). Errors other than `SearchError` and
/// `CancellationError` are passed through unchanged; producers are expected to throw `SearchError`.
public func answerStream(
    _ produce: @escaping @Sendable (_ emit: @escaping @Sendable (AnswerEvent) -> Void) async throws -> Void
) -> AsyncThrowingStream<AnswerEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                try await produce { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

/// Caps provider-supplied error text before it is shown to the user.
public func cappedMessage(_ text: String, limit: Int = 200) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > limit else { return trimmed }
    return String(trimmed.prefix(limit)) + "…"
}

/// Percent-encodes a form body (`application/x-www-form-urlencoded`).
public func formBody(_ fields: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let encoded = fields.map { key, value in
        let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
        let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return "\(k)=\(v)"
    }
    return Data(encoded.joined(separator: "&").utf8)
}

/// Parses a form body or query string into name → value (the last value wins).
public func parseForm(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let decode: (Substring) -> String = {
            String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0)
        }
        out[decode(parts[0])] = parts.count > 1 ? decode(parts[1]) : ""
    }
    return out
}
