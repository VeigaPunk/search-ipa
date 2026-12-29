import Foundation
import XCTest
@testable import SearchCore

/// Records every request and answers from a handler. Streamed responses split the handler's body
/// into lines, so a fixture file of SSE text replays as the provider would send it.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) throws -> HTTPResponse

    private let lock = NSLock()
    private var recorded: [HTTPRequest] = []
    private var handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    /// Answers requests in order from `responses`; extra requests get a 500.
    convenience init(responses: [HTTPResponse]) {
        let queue = ResponseQueue(responses)
        self.init { _ in queue.next() }
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func setHandler(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let handler = record(request)
        return try handler(request)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        try Task.checkCancellation()
        let handler = record(request)
        let response = try handler(request)
        var lines = response.text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        if lines.last == "" { lines.removeLast() }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
        return HTTPStreamResponse(status: response.status, headers: response.headers, lines: stream)
    }

    private func record(_ request: HTTPRequest) -> Handler {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
        return handler
    }
}

final class ResponseQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [HTTPResponse]

    init(_ responses: [HTTPResponse]) { self.responses = responses }

    func next() -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        return responses.isEmpty ? HTTPResponse(status: 500, text: "no more fixture responses") : responses.removeFirst()
    }
}

/// A credential source with fixed credentials per provider. `rejectedReplacement` is what
/// `credential(rejected:)` returns (default: the same credential, meaning "no new one").
final class FakeCredentials: CredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    var byProvider: [Provider: Credential]
    var active: Provider?
    var rejectedReplacement: Credential?
    private(set) var rejectedCalls: [Credential] = []

    init(_ credentials: [Credential], active: Provider? = nil) {
        byProvider = Dictionary(credentials.map { ($0.provider, $0) }, uniquingKeysWith: { _, last in last })
        self.active = active ?? credentials.first?.provider
    }

    func credential(forceRefresh: Bool) async throws -> Credential {
        guard let active else { throw SearchError.signedOut() }
        return try await credential(for: active, forceRefresh: forceRefresh)
    }

    func credential(for provider: Provider, forceRefresh: Bool) async throws -> Credential {
        try stored(provider)
    }

    func credential(rejected: Credential) async throws -> Credential {
        replaced(rejected)
    }

    private func stored(_ provider: Provider) throws -> Credential {
        lock.lock()
        defer { lock.unlock() }
        guard let credential = byProvider[provider] else { throw SearchError.signedOut() }
        return credential
    }

    private func replaced(_ rejected: Credential) -> Credential {
        lock.lock()
        defer { lock.unlock() }
        rejectedCalls.append(rejected)
        if let replacement = rejectedReplacement {
            byProvider[replacement.provider] = replacement
            return replacement
        }
        return byProvider[rejected.provider] ?? rejected
    }
}

/// Reads `Fixtures/<name>` from the test bundle.
func fixture(_ name: String) throws -> String {
    guard let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil) else {
        throw XCTSkip("missing fixture \(name)")
    }
    return try String(contentsOf: url, encoding: .utf8)
}

/// Collects every event of `stream`; rethrows its failure.
func collect(_ stream: AsyncThrowingStream<AnswerEvent, Error>) async throws -> [AnswerEvent] {
    var events: [AnswerEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

/// The answer text the events build (all text deltas joined).
func answerText(_ events: [AnswerEvent]) -> String {
    events.compactMap { event in
        switch event {
        case let .textDelta(text), let .appText(text): return text
        default: return nil
        }
    }.joined()
}

/// The last source list the events carry.
func lastSources(_ events: [AnswerEvent]) -> [Source] {
    events.compactMap { if case let .sources(s) = $0 { return s }; return nil }.last ?? []
}

/// The fixed instant tests use for "now": 2026-12-05T12:00:00Z.
let fixedNow = Date(timeIntervalSince1970: 1_796_472_000)
