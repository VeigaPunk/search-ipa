import Foundation

/// One `url_citation` annotation; indices are Unicode code-point offsets into the answer text, end exclusive.
struct ParallelUrlCitation: Equatable, Sendable {
    var url: String
    var title: String?
    var startIndex: Int
    var endIndex: Int
}

/// Answer text with `[n]` markers inserted and the source list those markers index (n = index + 1).
struct ParallelCitedAnswer: Equatable, Sendable {
    var text: String
    var sources: [Source]
}

/// Inserts `[n]` citation markers into an answer and builds the source list they index.
///
/// Markers are inserted at citation ends and numbering follows first appearance in the text, so
/// `[n]` always indexes `sources[n - 1]` and no marker exists without its source.
enum ParallelCitations {

    /// Renders `text` with markers for `citations`, followed by every still-uncited entry of `readPages`.
    static func apply(text: String, citations: [ParallelUrlCitation], readPages: [Source]) -> ParallelCitedAnswer {
        let scalars = Array(text.unicodeScalars)
        let count = scalars.count
        let ordered: [Positioned] = citations.enumerated().compactMap { index, citation in
            let url = citation.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { return nil }
            let end = min(max(citation.endIndex, 0), count)
            let start = min(max(citation.startIndex, 0), end)
            let title = citation.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Positioned(
                url: url,
                key: sourceKey(url),
                title: (title?.isEmpty ?? true) ? nil : title,
                position: markerOffset(scalars, end),
                start: start,
                order: index
            )
        }.sorted { ($0.position, $0.start, $0.order) < ($1.position, $1.start, $1.order) }

        var firstTitles: [String: String] = [:]
        for citation in ordered {
            guard let title = citation.title, firstTitles[citation.key] == nil else { continue }
            firstTitles[citation.key] = title
        }

        var numberByKey: [String: Int] = [:]
        var numbersAt: [Int: Set<Int>] = [:]
        var sources: [Source] = []
        for citation in ordered {
            let number: Int
            if let known = numberByKey[citation.key] {
                number = known
            } else {
                sources.append(Source(url: citation.url, title: firstTitles[citation.key] ?? pageSource(citation.url).title))
                number = sources.count
                numberByKey[citation.key] = number
            }
            numbersAt[citation.position, default: []].insert(number)
        }

        var knownKeys = Set(numberByKey.keys)
        for page in readPages where knownKeys.insert(sourceKey(page.url.trimmingCharacters(in: .whitespacesAndNewlines))).inserted {
            sources.append(page)
        }

        return ParallelCitedAnswer(text: insertMarkers(scalars, numbersAt), sources: sources)
    }

    /// Source for a page known only by URL: title = host without a leading "www.", or the URL when it has no host.
    static func pageSource(_ url: String) -> Source {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = URL(string: trimmed)?.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return Source(url: trimmed, title: host.isEmpty ? trimmed : host)
    }

    /// The URL without one trailing slash, so `…/x` and `…/x/` are the same source.
    private static func sourceKey(_ url: String) -> String {
        url.hasSuffix("/") ? String(url.dropLast()) : url
    }

    private static func insertMarkers(_ scalars: [Unicode.Scalar], _ numbersAt: [Int: Set<Int>]) -> String {
        var out = String.UnicodeScalarView()
        guard !scalars.isEmpty, !numbersAt.isEmpty else {
            out.append(contentsOf: scalars)
            return String(out)
        }
        var cursor = 0
        for position in numbersAt.keys.sorted() {
            out.append(contentsOf: scalars[cursor..<position])
            for number in numbersAt[position]!.sorted() { out.append(contentsOf: "[\(number)]".unicodeScalars) }
            cursor = position
        }
        out.append(contentsOf: scalars[cursor...])
        return String(out)
    }

    /// Moves a citation end back over trailing whitespace and forward to the end of a word it splits.
    private static func markerOffset(_ scalars: [Unicode.Scalar], _ end: Int) -> Int {
        var position = end
        while position > 0, scalars[position - 1].properties.isWhitespace { position -= 1 }
        while position >= 1, position < scalars.count,
              isLetterOrDigit(scalars[position - 1]), isLetterOrDigit(scalars[position]) {
            position += 1
        }
        return position
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
            return true
        default:
            return false
        }
    }

    private struct Positioned {
        var url: String
        var key: String
        var title: String?
        var position: Int
        var start: Int
        var order: Int
    }
}
