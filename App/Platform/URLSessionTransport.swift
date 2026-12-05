import Foundation
import SearchCore

/// `HTTPTransport` over `URLSession`. Never follows redirects (a provider credential must not be
/// carried to another host); maps connectivity failures to `SearchError(.network)`.
final class URLSessionTransport: NSObject, HTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 2 * 60 * 60
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            let (data, response) = try await session.data(for: urlRequest(request, idleTimeout: 60))
            let http = response as? HTTPURLResponse
            return HTTPResponse(status: http?.statusCode ?? 0, headers: headers(of: http), body: data)
        } catch {
            throw mapped(error, request)
        }
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: urlRequest(request, idleTimeout: 60 * 60))
        } catch {
            throw mapped(error, request)
        }
        let http = response as? HTTPURLResponse
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                // Not `bytes.lines`: it drops empty lines, which delimit server-sent events.
                var buffer = Data()
                do {
                    for try await byte in bytes {
                        if byte == UInt8(ascii: "\n") {
                            if buffer.last == UInt8(ascii: "\r") { buffer.removeLast() }
                            continuation.yield(String(decoding: buffer, as: UTF8.self))
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(byte)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: self.mapped(error, request))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(status: http?.statusCode ?? 0, headers: headers(of: http), lines: lines)
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    // MARK: Helpers

    /// `idleTimeout` is the longest silence allowed. Streams get an hour: like the Android app,
    /// an answer stream has no practical idle timeout (a Research answer can stay quiet for minutes).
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
