import Foundation

/// Parses the result formats of Exa's MCP search tools.
enum McpSearchResults {
    private static let notAvailable = "N/A"
    private static let noResults = "No search results found."
    private static let headerLines = 4
    private static let whitespace = McpRegex(#"\s+"#)
    private static let markdownLink = McpRegex(#"!?\[([^\]]*)\]\([^)]*\)"#)
    private static let titleSuffix = McpRegex(#"\s+([|\-–—])\s+([^|\-–—]{1,40})$"#)

    /// `web_search_exa` text: optional `Note:` lines, then records separated by a `---` line between
    /// blank lines, each `Title:`, `URL:`, `Published:`, `Author:` (`N/A` when unknown) followed by
    /// `Highlights:` lines or a `Text:` block. Only the start of a record can hold its header: a
    /// `Title:` / `URL:` pair inside page text stays page text, so a page cannot add a source.
    static func parseWebSearch(_ text: String) -> [Source] {
        let lines = splitLines(text)
        var records: [ArraySlice<String>] = []
        var start = 0
        for i in lines.indices where lines[i] == "---" && i > 0 && lines[i - 1].isEmpty && i + 1 < lines.count && lines[i + 1].isEmpty {
            records.append(lines[start..<i])
            start = i + 1
        }
        records.append(lines[start..<lines.count])
        let sources = records.compactMap { segment -> Source? in
            let head = Array(segment.drop { $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.hasPrefix("Note: ") })
            guard head.count >= 2, head[0].hasPrefix("Title: "), head[1].hasPrefix("URL: ") else { return nil }
            return record(head)
        }
        return distinct(sources) { normalizeUrl($0.url) }
    }

    private static func record(_ lines: [String]) -> Source? {
        func header(_ prefix: String) -> String? {
            guard let line = lines.prefix(headerLines).first(where: { $0.hasPrefix(prefix) }) else { return nil }
            let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return value.isEmpty || value == notAvailable ? nil : value
        }
        guard let url = header("URL: "), isWebUrl(url) else { return nil }
        var body = ""
        if let bodyStart = lines.firstIndex(where: { $0 == "Highlights:" || $0.hasPrefix("Text: ") }) {
            body = lines[bodyStart...].joined(separator: "\n")
            if body.hasPrefix("Highlights:") { body.removeFirst("Highlights:".count) }
            if body.hasPrefix("Text: ") { body.removeFirst("Text: ".count) }
        }
        var source = Source(url: url, title: header("Title: ") ?? "", publishedDate: header("Published: "),
                            author: header("Author: "), snippet: snippet(body))
        if source.title.isEmpty { source.title = source.domain }
        return source
    }

    /// `web_search_advanced_exa` text: the Exa search response as JSON (`results[]` with url, title,
    /// image, highlights …), or the server's "No search results found." notice. Anything else is
    /// unreadable, not an empty feed.
    static func parseAdvanced(_ text: String) throws -> [DiscoverItem] {
        if text.hasPrefix(noResults) { return [] }
        guard let root = JSON.parse(text), root.object != nil, let results = root["results"]?.array else {
            throw McpErrors.unreadable()
        }
        return results.compactMap { result in
            guard result.object != nil, let url = result["url"]?.string, isWebUrl(url) else { return nil }
            return DiscoverItem(
                title: result["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                url: url,
                summary: summary(result),
                image: result["image"]?.string.flatMap { isWebUrl($0) ? $0 : nil },
                favicon: result["favicon"]?.string.flatMap { isWebUrl($0) ? $0 : nil },
                publishedDate: result["publishedDate"]?.string
            )
        }
    }

    private static func summary(_ result: JSON) -> String? {
        if let text = result["summary"]?.string.flatMap({ snippet($0) }) { return text }
        if let highlights = result["highlights"]?.array,
           let text = snippet(highlights.compactMap(\.string).joined(separator: "\n")) {
            return text
        }
        return result["text"]?.string.flatMap { snippet($0) }
    }

    /// Discover feed: articles only (no home or section pages), one per URL and per headline, newest
    /// first, at most `limit`.
    static func discoverFeed(_ items: [DiscoverItem], limit: Int = 20) -> [DiscoverItem] {
        var feed = items
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && isWebUrl($0.url) && !isIndexPage($0.url) }
            .map { item -> DiscoverItem in
                var item = item
                item.title = headline(item.title)
                return item
            }
        feed = distinct(feed) { normalizeUrl($0.url) }
        feed = distinct(feed) { $0.title.lowercased() }
        // Stable: equal dates keep their order.
        let keyed = feed.enumerated().map { (index: $0.offset, date: publishedInstant($0.element.publishedDate), item: $0.element) }
        let sorted = keyed.sorted { a, b in
            let da = a.date ?? .distantPast, db = b.date ?? .distantPast
            return da != db ? da > db : a.index < b.index
        }
        return Array(sorted.prefix(limit).map(\.item))
    }

    /// A one-paragraph preview of search highlights or page text, without Markdown furniture.
    static func snippet(_ raw: String, max: Int = 240) -> String? {
        let joined = splitLines(raw)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !($0.isEmpty || $0 == "..." || $0 == "---" || $0.hasPrefix("|") || $0.hasPrefix("![")) }
            .map { line -> String in
                let stripped = String(line.drop { $0 == "#" || $0 == ">" || $0 == " " })
                return markdownLink.replace(in: stripped, with: "$1").replacingOccurrences(of: "**", with: "")
            }
            .joined(separator: " ")
        let text = whitespace.replace(in: joined, with: " ").trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        if text.count <= max { return text }
        var head = String(text.prefix(max))
        if let space = head.lastIndex(of: " ") { head = String(head[..<space]) }
        while let last = head.last, ",;:.…".contains(last) { head.removeLast() }
        return head + "…"
    }

    /// "Headline | Site Name" or "Headline - Site" → "Headline", leaving short titles alone.
    static func headline(_ title: String) -> String {
        var result = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<2 {
            let ns = result as NSString
            guard let match = titleSuffix.regex.firstMatch(in: result, range: NSRange(location: 0, length: ns.length)) else {
                return result
            }
            let separator = ns.substring(with: match.range(at: 1))
            let tail = ns.substring(with: match.range(at: 2))
            let siteName = separator == "|" ||
                (tail.first?.isUppercase == true && tail.trimmingCharacters(in: .whitespaces).components(separatedBy: " ").count <= 4)
            let head = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
            if !siteName || head.count < 25 { return result }
            result = head
        }
        return result
    }

    /// Host without "www.", path without trailing slash, no fragment or utm_* parameters.
    static func normalizeUrl(_ url: String) -> String {
        guard isWebUrl(url), let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
              let host = parts.host?.lowercased() else {
            return url.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let items = (parts.queryItems ?? []).filter { !$0.name.hasPrefix("utm_") }
        let names = Array(Set(items.map(\.name))).sorted()
        let query = names.map { name in
            items.filter { $0.name == name }.map { "\(name)=\($0.value ?? "")" }.joined(separator: "&")
        }.joined(separator: "&")
        var out = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        out += path
        if !query.isEmpty { out += "?" + query }
        return out
    }

    static func isWebUrl(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty else { return false }
        return true
    }

    /// Home pages and bare section pages such as `/tech` or `/news`.
    private static func isIndexPage(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)) else { return true }
        let segments = parts.path.split(separator: "/").map(String.init)
        if segments.isEmpty { return true }
        return segments.count == 1 && segments[0].count < 25 &&
            !segments[0].contains { $0 == "-" || $0 == "_" || $0.isNumber }
    }

    /// An ISO-8601 instant, offset date-time or plain date; nil when unparseable.
    static func publishedInstant(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [
            [.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime], [.withFullDate],
        ] {
            formatter.formatOptions = options
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    /// Lines split at "\n", "\r\n" or "\r", like Kotlin's `lines()`.
    static func splitLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    static func distinct<T, K: Hashable>(_ items: [T], by key: (T) -> K) -> [T] {
        var seen = Set<K>()
        return items.filter { seen.insert(key($0)).inserted }
    }
}
