import Foundation

/// Text helpers of the Brave Search backend: HTML cleanup of result fields, readable titles for
/// citation URLs, Brave's date formats, and length limits counted the way the Android app counts.
enum BraveText {
    static let whitespace = regex("\\s+")
    static let htmlTag = regex("<[^>]+>")
    private static let titleExtension = regex("\\.(html?|php|aspx?|shtml)$", options: .caseInsensitive)
    private static let entity = regex("&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z][a-zA-Z0-9]{1,9});")
    /// An asterisk that is not surrounded by spaces, so Markdown could read it as emphasis.
    static let emphasisAsterisk = regex("(?<!\\s)\\*|\\*(?!\\s)")
    /// An underscore that is not inside a word, so Markdown could read it as emphasis.
    static let emphasisUnderscore = regex("(?<![\\p{L}\\p{N}])_|_(?![\\p{L}\\p{N}])")
    private static let dateTime = regex(
        "^(\\d{4})-(\\d{2})-(\\d{2})(?:[Tt](\\d{2}):(\\d{2})(?::(\\d{2})(?:[.,](\\d{1,9}))?)?(Z|z|[+-]\\d{2}(?::?\\d{2})?)?)?$"
    )

    /// The named entities search results use in titles and snippets; `nbsp` becomes a plain space.
    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "middot": "·", "bull": "•",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»",
        "copy": "©", "reg": "®", "trade": "™", "deg": "°", "euro": "€", "pound": "£",
        "times": "×", "eacute": "é",
    ]

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // The patterns are constants; a bad one is a programming error.
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// Runs of white space as one space, trimmed.
    static func collapseWhitespace(_ text: String) -> String {
        replace(whitespace, in: text, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes HTML tags and decodes the entities Brave emits; nil when nothing readable is left.
    static func clean(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let text = collapseWhitespace(decodeHtmlEntities(replace(htmlTag, in: value, with: " ")))
        return text.isEmpty ? nil : text
    }

    /// Decodes named and numeric HTML entities in one pass, so `&amp;lt;` becomes `&lt;` and no
    /// further. An entity that is unknown or names no character stays as written.
    static func decodeHtmlEntities(_ text: String) -> String {
        let matches = entity.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = text.startIndex
        for match in matches {
            guard let whole = Range(match.range, in: text), let nameRange = Range(match.range(at: 1), in: text) else { continue }
            out += text[cursor..<whole.lowerBound]
            let name = text[nameRange]
            let decoded: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                decoded = codePointText(Int(name.dropFirst(2), radix: 16))
            } else if name.hasPrefix("#") {
                decoded = codePointText(Int(name.dropFirst()))
            } else {
                decoded = namedEntities[String(name)]
            }
            out += decoded ?? String(text[whole])
            cursor = whole.upperBound
        }
        out += text[cursor...]
        return out
    }

    /// The character for `codePoint`; nil for a control character, a surrogate or a value outside Unicode.
    private static func codePointText(_ codePoint: Int?) -> String? {
        guard let codePoint, (0...0x10FFFF).contains(codePoint) else { return nil }
        if codePoint == 0xA0 { return " " }
        if codePoint <= 0x1F || (0x7F...0x9F).contains(codePoint) { return nil }
        guard let scalar = Unicode.Scalar(UInt32(codePoint)) else { return nil }
        return String(Character(scalar))
    }

    /// Host without a leading "www." plus a readable last path segment, e.g. "Lady gaga discography – example.com".
    static func readableTitle(_ url: String) -> String {
        let components = URLComponents(string: url)
        let bareHost = components?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        let host = bareHost.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? url
        guard let path = components?.percentEncodedPath,
              let segment = path.split(separator: "/").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return host }
        let raw = String(segment)
        let decoded = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
        let stem = replace(titleExtension, in: decoded, with: "")
        guard looksLikeWords(stem) else { return host }
        let words = collapseWhitespace(
            stem.replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "+", with: " ")
        )
        guard let first = words.first else { return host }
        return String(first).uppercased() + words.dropFirst() + " – " + host
    }

    private static func looksLikeWords(_ stem: String) -> Bool {
        if stem.filter(\.isLetter).count < 3 { return false }
        return !stem.allSatisfy { $0.isHexDigit }
    }

    /// The instant a Brave `page_age` names: ISO-8601 with or without a zone (no zone is UTC), or a date.
    static func publishedInstant(_ value: String?) -> Date? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let match = dateTime.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
        else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: value).map { String(value[$0]) }
        }
        func number(_ index: Int) -> Int { group(index).flatMap { Int($0) } ?? 0 }
        let (year, month, day, hour, minute, second) = (number(1), number(2), number(3), number(4), number(5), number(6))
        guard (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let base = utc.date(from: components),
              utc.component(.day, from: base) == day
        else { return nil }
        var seconds = base.timeIntervalSince1970
        if let fraction = group(7) { seconds += Double("0." + fraction) ?? 0 }
        if let zone = group(8), zone != "Z", zone != "z" {
            let sign: Double = zone.hasPrefix("-") ? -1 : 1
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            let hours = Double(digits.prefix(2)) ?? 0
            let minutes = Double(digits.dropFirst(2)) ?? 0
            seconds -= sign * (hours * 3600 + minutes * 60)
        }
        return Date(timeIntervalSince1970: seconds)
    }

    /// `value` as `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` in UTC; nil when it is no date.
    static func isoDate(_ value: String?) -> String? {
        guard let instant = publishedInstant(value) else { return nil }
        let millis = (instant.timeIntervalSince1970 * 1000).rounded(.down)
        let whole = Date(timeIntervalSince1970: (millis / 1000).rounded(.down))
        let fraction = Int(millis - (millis / 1000).rounded(.down) * 1000)
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
        return "\(pad(c.year ?? 0, 4))-\(pad(c.month ?? 0, 2))-\(pad(c.day ?? 0, 2))T" +
            "\(pad(c.hour ?? 0, 2)):\(pad(c.minute ?? 0, 2)):\(pad(c.second ?? 0, 2)).\(pad(fraction, 3))Z"
    }

    /// The UTC calendar date of `date` minus `days`, as `yyyy-MM-dd`.
    static func utcDay(_ date: Date, minusDays days: Int = 0) -> String {
        let shifted = utc.date(byAdding: .day, value: -days, to: date) ?? date
        let c = utc.dateComponents([.year, .month, .day], from: shifted)
        return "\(pad(c.year ?? 0, 4))-\(pad(c.month ?? 0, 2))-\(pad(c.day ?? 0, 2))"
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return text.count >= width ? text : String(repeating: "0", count: width - text.count) + text
    }

    /// At most `limit` UTF-16 units of `text` (the Android app's `take`), never splitting a character
    /// outside the Basic Multilingual Plane.
    static func prefixUTF16(_ text: String, _ limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var used = 0
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let width = scalar.utf16.count
            if used + width > limit { break }
            scalars.append(scalar)
            used += width
        }
        return String(scalars)
    }

    /// At most the first `count` code points of `text`.
    static func prefixScalars(_ text: String, _ count: Int) -> String {
        guard text.unicodeScalars.count > count else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(count)))
    }

    /// Words split on any Unicode white space (an ideographic space too), at most `limit`.
    static func words(_ text: String, limit: Int) -> [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value == 0x85 {
                if !current.isEmpty {
                    words.append(String(current))
                    if words.count == limit { return words }
                    current = String.UnicodeScalarView()
                }
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty, words.count < limit { words.append(String(current)) }
        return words
    }
}
