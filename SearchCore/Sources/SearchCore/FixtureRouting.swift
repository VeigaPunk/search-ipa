import Foundation

/// Debug-only: sends each provider host to its prefix on the local fixture server
/// (`tools/fixture-server`), keeping method, headers, path, query and body. Every other host passes
/// through untouched. Mirrors the Android `fixture` build's interceptor.
public struct HostRewritingTransport: HTTPTransport {
    public static let routes: [String: String] = [
        "api.exa.ai": "/api",
        "mcp.exa.ai": "/mcp-host",
        "auth.exa.ai": "/auth",
        "api.parallel.ai": "/parallel-api",
        "platform.parallel.ai": "/parallel-auth",
        "api.search.brave.com": "/brave-api",
    ]

    private let base: URL
    private let inner: HTTPTransport

    public init(base: URL, inner: HTTPTransport) {
        self.base = base
        self.inner = inner
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await inner.send(rewritten(request))
    }

    public func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        try await inner.stream(rewritten(request))
    }

    /// `url` on the fixture server, or nil for a host it does not stand in for.
    public func rewrite(_ url: URL) -> URL? {
        guard let host = url.host, let prefix = Self.routes[host],
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let baseComponents = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = baseComponents.scheme
        components.host = baseComponents.host
        components.port = baseComponents.port
        components.percentEncodedPath = prefix + components.percentEncodedPath
        return components.url
    }

    private func rewritten(_ request: HTTPRequest) -> HTTPRequest {
        guard let url = rewrite(request.url) else { return request }
        var copy = request
        copy.url = url
        return copy
    }
}
