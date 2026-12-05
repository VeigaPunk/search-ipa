import Foundation
import XCTest
@testable import SearchCore

/// The instant auth tests start at (epoch millis), as in the Android tests.
let authNow: Int64 = 1_800_000_000_000

/// Secret storage in memory; `failWrites` makes every write fail like a refused Keychain write.
final class AuthMemoryStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var failing = false

    init(_ record: AuthRecord? = nil) {
        data = try? record?.encoded()
    }

    var record: AuthRecord {
        lock.lock()
        defer { lock.unlock() }
        return data.flatMap(AuthRecord.decode) ?? AuthRecord()
    }

    var raw: Data? {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    func setFailWrites(_ fail: Bool) {
        lock.lock()
        failing = fail
        lock.unlock()
    }

    func read() throws -> Data? { raw }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if failing { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }

    func delete() throws {
        lock.lock()
        data = nil
        lock.unlock()
    }
}

/// Virtual time: `sleep` advances the clock at once, so polling at a real 2 s interval runs in
/// microseconds. While `parked`, a sleep waits (really) until its task is cancelled.
final class AuthTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: Int64 = 0
    private var parked = false

    var elapsed: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return offset
    }

    func now() -> Date { Date(timeIntervalSince1970: Double(authNow + elapsed) / 1000) }

    func advance(_ millis: Int64) {
        lock.lock()
        offset += millis
        lock.unlock()
    }

    func park(_ park: Bool) {
        lock.lock()
        parked = park
        lock.unlock()
    }

    private var isParked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parked
    }

    func sleep(_ millis: Int64) async throws {
        if isParked { try await Task.sleep(nanoseconds: 60_000_000_000) }
        try Task.checkCancellation()
        advance(millis)
        await Task.yield()
    }
}

/// The web sign-in sheet and the browser. `respond` decides what the sheet returns for the
/// authorization URL; the default approves with `code-1`.
final class AuthFakePresenter: SignInPresenter, @unchecked Sendable {
    typealias Respond = @Sendable (URL) async throws -> URL

    private let lock = NSLock()
    private let respond: Respond
    private let onOpen: @Sendable (URL) -> Void
    private var authenticatedURLs: [URL] = []
    private var openedURLs: [URL] = []
    private var schemes: [String] = []

    init(respond: @escaping Respond = { AuthFakePresenter.approve($0) }, onOpen: @escaping @Sendable (URL) -> Void = { _ in }) {
        self.respond = respond
        self.onOpen = onOpen
    }

    var authenticated: [URL] { lock.lock(); defer { lock.unlock() }; return authenticatedURLs }
    var opened: [URL] { lock.lock(); defer { lock.unlock() }; return openedURLs }
    var callbackSchemes: [String] { lock.lock(); defer { lock.unlock() }; return schemes }

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        record { $0.authenticatedURLs.append(url); $0.schemes.append(callbackScheme) }
        return try await respond(url)
    }

    func open(_ url: URL) async {
        record { $0.openedURLs.append(url) }
        onOpen(url)
    }

    private func record(_ change: (AuthFakePresenter) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(self)
    }

    /// The redirect Exa sends after the user approves: `code` and the request's own `state`.
    static func approve(_ url: URL, code: String = "code-1") -> URL {
        authRedirect("code=\(code)&state=\(authQuery(url)["state"] ?? "")")
    }

    /// A user who closes the sheet.
    static let backOut: Respond = { _ in throw SearchError(.cancelled, "Sign-in was cancelled.") }

    /// A sheet that stays open until its task is cancelled.
    static let stayOpen: Respond = { _ in
        try await Task.sleep(nanoseconds: 60_000_000_000)
        throw CancellationError()
    }
}

func authRedirect(_ query: String) -> URL { URL(string: "com.searchapk.app:/oauth2redirect?\(query)")! }

/// Query items of `url`, by name.
func authQuery(_ url: URL) -> [String: String] { HTTPRequest(url: url).query }

/// The form fields of a request body.
func authForm(_ request: HTTPRequest) -> [String: String] {
    parseForm(String(decoding: request.body ?? Data(), as: UTF8.self))
}

func authJSON(_ status: Int, _ body: String) -> HTTPResponse {
    HTTPResponse(status: status, headers: ["Content-Type": "application/json"], text: body)
}

func authOAuthError(_ error: String, _ description: String, status: Int = 400) -> HTTPResponse {
    authJSON(status, #"{"error":"\#(error)","error_description":"\#(description)"}"#)
}

func authTokenJSON(_ access: String, _ refresh: String?, expiresIn: Int64? = 3600) -> String {
    var text = #"{"access_token":"\#(access)","token_type":"Bearer","scope":"mcp:tools""#
    if let refresh { text += #","refresh_token":"\#(refresh)""# }
    if let expiresIn { text += #","expires_in":\#(expiresIn)"# }
    return text + "}"
}

/// Parallel's answer while the user has not approved yet.
func authPending() -> HTTPResponse {
    authOAuthError("authorization_pending", "The user has not yet completed authorization")
}

/// Parallel's token response: the access token is the user's API key.
func authApproved() throws -> HTTPResponse { authJSON(200, try fixture("Auth/parallel-approved.json")) }

/// A JWT-shaped token whose payload is `payload`; the signature is not meaningful.
func authJWT(_ payload: String) -> String {
    [#"{"alg":"RS256","kid":"prod-1"}"#, payload, "sig"].map { Pkce.base64URL(Array($0.utf8)) }.joined(separator: ".")
}

/// Waits (briefly, in real time) until `condition` holds.
func authEventually(_ message: String = "condition", _ condition: () -> Bool) async {
    for _ in 0..<2_000 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("timed out waiting for \(message)")
}

/// The error `body` throws, as a `SearchError`; fails the test when it throws nothing or something else.
func authError(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async -> SearchError? {
    do {
        try await body()
        XCTFail("expected SearchError", file: file, line: line)
    } catch let error as SearchError {
        return error
    } catch {
        XCTFail("expected SearchError, got \(error)", file: file, line: line)
    }
    return nil
}

/// Exa's, Parallel's and Brave's servers as the app sees them, behind one `FakeTransport` that
/// routes by host and path. Shapes follow the Android test fakes and the fixture server: Exa's
/// metadata names paths that differ from the built-in fallbacks (so tests prove it is used);
/// Parallel's registration demands `redirect_uris`, its device endpoint takes only form bodies, and
/// its token endpoint answers per RFC 8628; a bad key gets Parallel's 401 and Brave's 422.
final class AuthFakeProviders: @unchecked Sendable {
    typealias Answer = @Sendable (HTTPRequest) throws -> HTTPResponse

    let transport: FakeTransport
    private let lock = NSLock()
    private var exaRegistrations = 0
    private var parallelRegistrations = 0
    private var deviceCodes = 0
    private var devices: [String: String] = [:]

    // Behaviour, set by tests.
    var exaRejectedClients: Set<String> { get { read { $0.exaRejected } } set { write { $0.exaRejected = newValue } } }
    var exaToken: Answer { get { read { $0.exaToken } } set { write { $0.exaToken = newValue } } }
    var exaMetadataStatus: Int { get { read { $0.metadataStatus } } set { write { $0.metadataStatus = newValue } } }
    var exaApiKeyStatus: Int { get { read { $0.apiKeyStatus } } set { write { $0.apiKeyStatus = newValue } } }
    var deviceToken: Answer { get { read { $0.deviceToken } } set { write { $0.deviceToken = newValue } } }
    var parallelRejectedClients: Set<String> { get { read { $0.parallelRejected } } set { write { $0.parallelRejected = newValue } } }
    var deviceExpiresIn: Int { get { read { $0.deviceExpiresIn } } set { write { $0.deviceExpiresIn = newValue } } }
    var parallelAnswer: HTTPResponse? { get { read { $0.parallelAnswer } } set { write { $0.parallelAnswer = newValue } } }
    var braveAnswer: HTTPResponse? { get { read { $0.braveAnswer } } set { write { $0.braveAnswer = newValue } } }
    /// Hosts that cannot be reached (the transport throws its network error).
    var offline: Set<String> { get { read { $0.offline } } set { write { $0.offline = newValue } } }

    private struct Behaviour {
        var exaRejected: Set<String> = []
        var exaToken: Answer = { _ in authJSON(200, authTokenJSON("access-1", "refresh-1")) }
        var metadataStatus = 200
        var apiKeyStatus = 200
        var deviceToken: Answer = { _ in authPending() }
        var parallelRejected: Set<String> = []
        var deviceExpiresIn = 600
        var parallelAnswer: HTTPResponse?
        var braveAnswer: HTTPResponse?
        var offline: Set<String> = []
    }

    private var behaviour = Behaviour()

    init() {
        transport = FakeTransport { _ in HTTPResponse(status: 500) }
        transport.setHandler { [weak self] request in try self?.route(request) ?? HTTPResponse(status: 500) }
    }

    /// Registers `deviceCode` as issued to `clientId`, as for a code issued before the test.
    func knowDevice(_ deviceCode: String, clientId: String) { write { _ in devices[deviceCode] = clientId } }

    func requests(_ host: String, _ path: String) -> [HTTPRequest] {
        transport.requests.filter { $0.url.host == host && $0.url.path == path }
    }

    func requests(host: String) -> [HTTPRequest] { transport.requests.filter { $0.url.host == host } }

    /// Requests to every host, as `host/path`.
    var paths: [String] { transport.requests.map { "\($0.url.host ?? "")\($0.url.path)" } }

    private func read<T>(_ body: (Behaviour) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(behaviour)
    }

    private func write(_ body: (inout Behaviour) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&behaviour)
    }

    private func route(_ request: HTTPRequest) throws -> HTTPResponse {
        let current = read { $0 }
        let host = request.url.host ?? ""
        if current.offline.contains(host) { throw SearchError(.network, "The Internet connection appears to be offline.") }
        let path = request.url.path
        switch (host, path) {
        case ("auth.exa.ai", "/.well-known/oauth-authorization-server"):
            return current.metadataStatus == 200
                ? authJSON(200, try fixture("Auth/exa-metadata.json"))
                : HTTPResponse(status: current.metadataStatus, text: "<html>Not found</html>")
        case ("auth.exa.ai", "/oauth/register"):
            let number = locked { exaRegistrations += 1; return exaRegistrations }
            return authJSON(201, #"{"client_id":"mcp_test_\#(number)","token_endpoint_auth_method":"none"}"#)
        case ("auth.exa.ai", "/oauth/authorize"):
            if current.exaRejected.contains(request.query["client_id"] ?? "") {
                return HTTPResponse(status: 200, text: "<h1>Invalid authorization request</h1>")
            }
            return HTTPResponse(status: 307, headers: ["Location": "/?callbackUrl=x"])
        case ("auth.exa.ai", "/oauth/token"):
            return try current.exaToken(request)
        case ("auth.exa.ai", "/oauth/revoke"):
            return HTTPResponse(status: 200)
        case ("api.exa.ai", "/websets/v0/teams/me"):
            return authJSON(current.apiKeyStatus, #"{"object":"team","id":"t","name":"Team"}"#)
        case ("platform.parallel.ai", "/.well-known/oauth-authorization-server"):
            return authJSON(200, try fixture("Auth/parallel-metadata.json"))
        case ("platform.parallel.ai", "/getKeys/register"):
            guard let uris = request.jsonBody?["redirect_uris"]?.array, !uris.isEmpty else {
                return authOAuthError("invalid_client_metadata", "redirect_uris must be a non-empty array of strings")
            }
            let number = locked { parallelRegistrations += 1; return parallelRegistrations }
            return authJSON(201, #"{"client_id":"search-for-android-\#(number)","token_endpoint_auth_method":"none"}"#)
        case ("platform.parallel.ai", "/getKeys/device/code"):
            guard request.header("Content-Type")?.hasPrefix("application/x-www-form-urlencoded") == true else {
                return authOAuthError("invalid_request", "Content-Type must be application/x-www-form-urlencoded")
            }
            guard let clientId = authForm(request)["client_id"] else { return authOAuthError("invalid_request", "client_id is required") }
            if current.parallelRejected.contains(clientId) { return authOAuthError("invalid_client", "Unknown client_id", status: 401) }
            let code = locked { () -> String in
                deviceCodes += 1
                devices["dc-\(deviceCodes)"] = clientId
                return "dc-\(deviceCodes)"
            }
            let body = try fixture("Auth/parallel-device-code.json")
                .replacingOccurrences(of: "DEVICE_CODE", with: code)
                .replacingOccurrences(of: "EXPIRES_IN", with: String(current.deviceExpiresIn))
            return authJSON(200, body)
        case ("platform.parallel.ai", "/getKeys/token"):
            let fields = authForm(request)
            let owner = locked { devices[fields["device_code"] ?? ""] }
            if fields["grant_type"] != OAuthConfig.deviceCodeGrant { return authOAuthError("unsupported_grant_type", "Unsupported grant_type") }
            guard let owner else { return authOAuthError("invalid_grant", "Device code not found") }
            if owner != fields["client_id"] { return authOAuthError("invalid_request", "client_id mismatch") }
            return try current.deviceToken(request)
        case ("api.parallel.ai", _):
            guard let key = request.header("x-api-key") else { return authJSON(401, #"{"code":16,"message":"No API key provided (C.0)"}"#) }
            if key != "parallel-key-0123456789" { return authJSON(401, #"{"code":16,"message":"Invalid API key (C.1)"}"#) }
            if let answer = current.parallelAnswer { return answer }
            return path == "/v1/monitors/stats" ? authJSON(200, #"{"total":0,"processor_counts":{}}"#) : HTTPResponse(status: 404)
        case ("api.search.brave.com", _):
            guard let key = request.header("X-Subscription-Token") else {
                return authJSON(422, #"{"error":{"code":"VALIDATION","detail":"Unable to validate request parameter(s)"},"type":"ErrorResponse"}"#)
            }
            if key != "BSA-brave-key-0123456789" { return authJSON(422, try fixture("Auth/brave-invalid-token.json")) }
            if let answer = current.braveAnswer { return answer }
            return authJSON(200, #"{"type":"search","query":{"original":"brave"},"web":{"type":"search","results":[]}}"#)
        default:
            return HTTPResponse(status: 404)
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// A Brave `ErrorResponse` body with `code`.
func authBraveError(_ status: Int, _ code: String, _ detail: String) -> HTTPResponse {
    authJSON(status, #"{"error":{"code":"\#(code)","detail":"\#(detail)","status":\#(status)},"type":"ErrorResponse"}"#)
}
