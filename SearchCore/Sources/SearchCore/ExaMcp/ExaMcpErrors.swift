import Foundation

/// Turns HTTP statuses, JSON-RPC errors and `isError` tool results into user-presentable `SearchError`s.
enum McpErrors {
    static let sessionExpired = "Your Exa session expired. Sign in again."
    static let outOfCredits = "Your Exa account is out of credits. Add credits at dashboard.exa.ai to keep searching."
    static let rateLimited = "Exa's rate limit was reached. Wait a moment, then try again."
    static let server = "Exa is having trouble right now. Try again in a moment."
    static let networkMessage = "Couldn't reach Exa. Check your connection and try again."
    static let agentTimeout = "Exa Agent ran out of time on this question. Try again, or pick a faster mode."
    static let unexpected = "Something went wrong while talking to Exa. Try again."

    /// Key the server sets in `_meta` on a result that reports its free-tier rate limit.
    private static let rateLimitedMeta = "ai.exa/rateLimited"
    private static let statusInText = McpRegex(#"\berror \((\d{3})\)"#)
    private static let errorPrefix = McpRegex(#"^\S+ error(?: \(\w+\))?:\s*"#)

    static func http(_ code: Int, _ detail: String?) -> SearchError {
        switch code {
        case 401: return SearchError(.unauthorized, sessionExpired)
        case 402: return SearchError(.outOfCredits, outOfCredits)
        case 403: return SearchError(.unauthorized, "Exa refused access for this account. Sign in again.")
        case 429: return SearchError(.rateLimited, rateLimited)
        case 500...: return SearchError(.server, server)
        default: return SearchError(.unknown, rejected(detail) ?? "Exa couldn't handle the request (HTTP \(code)).")
        }
    }

    static func network() -> SearchError { SearchError(.network, networkMessage) }

    static func rpc(_ code: Int?, _ message: String?) -> SearchError {
        if code == -32603 { return SearchError(.server, server) }
        return SearchError(.unknown, rejected(message) ?? "Exa couldn't handle the request.")
    }

    static func unreadable() -> SearchError { SearchError(.server, "Exa sent a reply the app couldn't read. Try again.") }

    static func endedEarly() -> SearchError {
        SearchError(.network, "The connection to Exa ended before the reply arrived. Try again.")
    }

    static func tool(_ name: String, _ result: McpToolResult) -> SearchError {
        if result.meta?[rateLimitedMeta]?.bool == true { return SearchError(.rateLimited, rateLimited) }
        if let structured = result.structured,
           structured["status"]?.string == "failed" || structured["error"] != nil {
            return agentFailed(structured["error"])
        }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = text.components(separatedBy: "\n").first
        let apiMessage = firstLine.map { errorPrefix.replace(in: $0, with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
        if let code = statusInText.firstMatch(text)?[1].flatMap({ Int($0) }) { return http(code, apiMessage) }
        if text.range(of: "rate limit", options: .caseInsensitive) != nil { return SearchError(.rateLimited, rateLimited) }
        let what = name == McpToolNames.agentRun ? "Exa Agent couldn't finish this answer" : "Exa couldn't complete the search"
        if let apiMessage {
            return SearchError(.unknown, "\(what): \(trimTrailingDots(clip(apiMessage))).")
        }
        return SearchError(.unknown, "\(what).")
    }

    /// A failed Agent run, from the `error` object of the Agent API run.
    static func agentFailed(_ error: JSON?) -> SearchError {
        let message = error?["message"]?.string.map(clip)
        switch error?["code"]?.string {
        case "CONCURRENCY_LIMIT_REACHED":
            return SearchError(.rateLimited, "Too many Exa Agent runs are active on your account. Wait for one to finish, then try again.")
        case "TIMEOUT":
            return SearchError(.server, agentTimeout)
        default:
            if let message { return SearchError(.server, "Exa Agent couldn't finish this answer: \(trimTrailingDots(message)).") }
            return SearchError(.server, "Exa Agent couldn't finish this answer.")
        }
    }

    private static func rejected(_ detail: String?) -> String? {
        guard let line = detail?.components(separatedBy: "\n").first(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        return "Exa couldn't handle the request: \(trimTrailingDots(clip(line)))."
    }

    static func clip(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 200 { return trimmed }
        var head = String(trimmed.prefix(199))
        while head.last?.isWhitespace == true { head.removeLast() }
        return head + "…"
    }

    private static func trimTrailingDots(_ text: String) -> String {
        var out = text
        while out.hasSuffix(".") { out.removeLast() }
        return out
    }
}

/// `NSRegularExpression` with the few operations this area needs (UTF-16 ranges handled here).
struct McpRegex: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String, options: NSRegularExpression.Options = []) {
        // Patterns are literals in this area; a bad one is a programming error.
        regex = try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Group 0 and each capture group of the first match (nil for a group that did not take part).
    func firstMatch(_ text: String) -> [String?]? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            let range = match.range(at: i)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
    }

    func contains(_ text: String) -> Bool { firstMatch(text) != nil }

    /// UTF-16 ranges of every match.
    func ranges(_ text: String) -> [NSRange] {
        regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    /// Group 1 of every match.
    func captures(_ text: String) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let range = match.range(at: 1)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
    }

    func replace(in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}
