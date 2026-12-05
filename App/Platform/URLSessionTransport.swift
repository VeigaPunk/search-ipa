import Foundation
import SearchCore

/// `HTTPTransport` over `URLSession`. Never follows redirects (a provider credential must not be
/// carried to another host); maps connectivity failures to `SearchError(.network)`; sends a `GET`
/// again after a transient failure (`RetryPolicy`).
final class URLSessionTransport: NSObject, HTTPTransport, URLSessionDataDelegate, @unchecked Sendable {
    /// Every time limit the transport applies, in one place.
    enum Timeouts {
        /// Longest silence on a plain request.
        static let request: TimeInterval = 60
        /// Longest silence on a stream. Like the Android app (read timeout 0 on answer streams), a
        /// stream has no practical idle limit: a Research answer can stay quiet for minutes.
        static let streamIdle: TimeInterval = 60 * 60
        /// Longest any one request may run, start to end (the session's resource timeout). Longer
        /// work is bounded by its provider client instead: an Exa account Research run is polled
        /// with plain requests and given up after `ExaMcpBackend`'s 30-minute research limit.
        static let total: TimeInterval = 2 * 60 * 60
    }

    private let retry = RetryPolicy()

    /// Running streams by task identifier; their chunks arrive through the session delegate.
    private let streamsLock = NSLock()
    private var streams: [Int: StreamReader] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = Timeouts.total
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let urlRequest = urlRequest(request, idleTimeout: Timeouts.request)
        do {
            return try await retry.run(request, isTransient: Self.isTransient) {
                let (data, response) = try await session.data(for: urlRequest)
                let http = response as? HTTPURLResponse
                return HTTPResponse(status: http?.statusCode ?? 0, headers: headers(of: http), body: data)
            }
        } catch {
            throw mapped(error, request)
        }
    }

    /// The body is read as `URLSession` delivers it, chunk by chunk, and split into lines by
    /// `LineSplitter` (which keeps the empty lines that delimit server-sent events).
    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        let task = session.dataTask(with: urlRequest(request, idleTimeout: Timeouts.streamIdle))
        var continuation: AsyncThrowingStream<String, Error>.Continuation?
        let lines = AsyncThrowingStream<String, Error> { continuation = $0 }
        guard let continuation else { preconditionFailure("AsyncThrowingStream runs its build closure at once") }
        continuation.onTermination = { _ in task.cancel() }
        let response: URLResponse
        do {
            response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<URLResponse, Error>) in
                    let reader = StreamReader(response: waiting, lines: continuation) { [weak self] error in
                        self?.mapped(error, request) ?? error
                    }
                    streamsLock.lock()
                    streams[task.taskIdentifier] = reader
                    streamsLock.unlock()
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw mapped(error, request)
        }
        let http = response as? HTTPURLResponse
        return HTTPStreamResponse(status: http?.statusCode ?? 0, headers: headers(of: http), lines: lines)
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    // Streams only: plain requests (`session.data(for:)`) collect their own bodies.

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        reader(dataTask)?.received(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        reader(dataTask)?.received(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        streamsLock.lock()
        let reader = streams.removeValue(forKey: task.taskIdentifier)
        streamsLock.unlock()
        reader?.completed(error)
    }

    private func reader(_ task: URLSessionTask) -> StreamReader? {
        streamsLock.lock()
        defer { streamsLock.unlock() }
        return streams[task.taskIdentifier]
    }

    // MARK: Helpers

    /// `idleTimeout` is the longest silence allowed.
    private func urlRequest(_ request: HTTPRequest, idleTimeout: TimeInterval) -> URLRequest {
        var out = URLRequest(url: request.url)
        out.timeoutInterval = idleTimeout
        out.httpMethod = request.method
        for (name, value) in request.headers { out.setValue(value, forHTTPHeaderField: name) }
        out.httpBody = request.body
        return out
    }

    private func headers(of response: HTTPURLResponse?) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response?.allHeaderFields ?? [:] {
            out[String(describing: key).lowercased()] = String(describing: value)
        }
        return out
    }

    /// A dropped or refused connection, which a second attempt a moment later often gets past. A
    /// timeout is not: it has already cost a full minute.
    private static func isTransient(_ error: Error) -> Bool {
        switch (error as? URLError)?.code {
        case .networkConnectionLost?, .cannotConnectToHost?, .dnsLookupFailed?: return true
        default: return false
        }
    }

    private func mapped(_ error: Error, _ request: HTTPRequest) -> Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if error is SearchError { return error }
        let host = request.url.host ?? "the provider"
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return SearchError(.network, "\(host) took too long to answer. Try again.")
        }
        return SearchError(.network, "Couldn't reach \(host). Check your connection and try again.")
    }
}

/// One stream's state: hands over the response, then the body's lines as its chunks arrive. Fed by
/// the session delegate on the session's serial delegate queue, one call at a time.
private final class StreamReader: @unchecked Sendable {
    private var response: CheckedContinuation<URLResponse, Error>?
    private let lines: AsyncThrowingStream<String, Error>.Continuation
    private let map: (Error) -> Error
    private var splitter = LineSplitter()

    init(response: CheckedContinuation<URLResponse, Error>, lines: AsyncThrowingStream<String, Error>.Continuation,
         map: @escaping (Error) -> Error) {
        self.response = response
        self.lines = lines
        self.map = map
    }

    func received(_ response: URLResponse) {
        self.response?.resume(returning: response)
        self.response = nil
    }

    func received(_ data: Data) {
        splitter.append(data) { lines.yield($0) }
    }

    func completed(_ error: Error?) {
        if let pending = response {
            response = nil
            pending.resume(throwing: error ?? URLError(.badServerResponse))
            lines.finish()
        } else if let error {
            lines.finish(throwing: map(error))
        } else {
            if let last = splitter.finish() { lines.yield(last) }
            lines.finish()
        }
    }
}
