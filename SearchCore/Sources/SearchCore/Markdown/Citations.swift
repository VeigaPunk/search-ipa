import Foundation

/// Which links the app opens. Links come from provider and model text: `file:`, `javascript:`,
/// app schemes and the like are never opened, only `http` and `https` (ThreadLinks.kt `isWebLink`).
public enum WebLink {
    /// True for an `http` or `https` link (scheme case-insensitive, surrounding whitespace ignored).
    public static func isWeb(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let scheme = trimmed[..<colon].lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// The URL to open for `string`, or nil when it is not a web link or does not parse.
    public static func url(_ string: String) -> URL? {
        guard isWeb(string) else { return nil }
        return URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Inline citation markers in answer Markdown (port of the Android `Citations`).
///
/// Answers cite sources as `[1]`, `[2, 3]` or `[1][2]`, where `n` refers to `sources[n - 1]`.
/// `linkify` rewrites every valid marker into one Markdown link per number, `[n](citation:n)`, which
/// the Markdown parser turns into `InlineRun.citation(n)`.
///
/// Left untouched: fenced and indented code blocks, inline code spans, escaped brackets, markers
/// with a number outside `1...sourceCount`, and anything that is part of a Markdown link
/// (`[1](url)`, `[text][1]`, `[1]: url`, link text such as `[see [1]](url)`).
public enum Citations {
    public static let scheme = "citation:"

    /// Citation number encoded in a link destination produced by `linkify`, or nil for any other link.
    public static func numberOf(_ destination: String) -> Int? {
        guard destination.hasPrefix(scheme) else { return nil }
        let digits = destination.dropFirst(scheme.count)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    public static func linkify(_ markdown: String, sourceCount: Int) -> String {
        rewrite(markdown, sourceCount: sourceCount) { n in "[\(n)](\(scheme)\(n))" }
    }

    /// Rewrites each `[n]` to `[mapping(n)]`; a marker whose mapping is nil (its source was dropped) is removed.
    public static func renumber(_ markdown: String, mapping: (Int) -> Int?) -> String {
        rewrite(markdown, sourceCount: Int.max) { n in mapping(n).map { "[\($0)]" } ?? "" }
    }

    /// Finished answers hide markers whose sources never arrived. A streaming answer keeps its
    /// markers once it has sources (they become citations); before any source has arrived its
    /// markers are hidden, with a marker still being written at the very end, so raw `[1]` text
    /// never shows while the answer streams.
    public static func displayable(_ markdown: String, sourceCount: Int, streaming: Bool) -> String {
        if streaming {
            guard sourceCount == 0 else { return markdown }
            return droppingTrailingPartialMarker(renumber(markdown) { _ in nil })
        }
        return renumber(markdown) { n in (n == 0 || n <= sourceCount) ? n : nil }
    }

    /// `text` without a trailing `[n`, `[n,` or `[n, m` (a marker cut off by the stream) and the space before it.
    private static func droppingTrailingPartialMarker(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var index = scalars.endIndex
        var digits = 0
        while index > scalars.startIndex {
            let previous = scalars.index(before: index)
            let c = scalars[previous]
            if isDigit(c) {
                digits += 1
            } else if c != "," && c != " " && c != "\t" {
                break
            }
            index = previous
        }
        guard digits > 0, index > scalars.startIndex else { return text }
        var open = scalars.index(before: index)
        guard scalars[open] == "[", isDigit(scalars[index]) else { return text }
        if open > scalars.startIndex {
            let before = scalars.index(before: open)
            // An escaped bracket is text, not a marker.
            if scalars[before] == "\\" { return text }
            if scalars[before] == " " { open = before }
        }
        return String(text.unicodeScalars[..<open])
    }

    /// For parsing a growing answer piece by piece: the lines where rewriting could restart, by
    /// line index, with each line's UTF-8 offset. Such a line is complete, follows an empty line
    /// outside any fence, and does not start with whitespace (so it cannot continue indented code).
    /// `hasDefinitions` is true when any line looks like a reference definition (`[label]: …`):
    /// those apply to the whole text, so it must be rewritten whole.
    static func independentLines(_ markdown: String) -> (starts: [Int: Int], hasDefinitions: Bool) {
        let all = Array(markdown.unicodeScalars)
        var starts: [Int: Int] = [:]
        var hasDefinitions = false
        var fence: Fence?
        var offset = 0
        var previousEmpty = false
        var itemIndent = 0
        for (index, line) in splitLinesKeepingEnds(all).enumerated() {
            if !hasDefinitions && definitionLabel(line, from: 0) != nil { hasDefinitions = true }
            if fence == nil, previousEmpty, line.last == "\n", let first = line.first,
               first != " ", first != "\t", first != "\n" {
                starts[index] = offset
            }
            let blank = isBlank(line)
            let indent = blank ? 0 : leadingIndent(line)
            if let open = fence, blank || indent >= open.itemIndent {
                if open.closes(line) { fence = nil }
            } else {
                fence = Fence.openedBy(line, itemIndent: itemIndent)
                if !blank { itemIndent = (fence == nil ? listItemIndent(line) : nil) ?? Swift.min(itemIndent, indent) }
            }
            previousEmpty = line.count == 1 && line[0] == "\n"
            for c in line { offset += UTF8.width(c) }
        }
        return (starts, hasDefinitions)
    }

    // MARK: - Rewriting

    private typealias Scalars = [Unicode.Scalar]

    private static func rewrite(_ markdown: String, sourceCount: Int, mapping: (Int) -> String) -> String {
        guard markdown.contains("[") else { return markdown }
        let all = Array(markdown.unicodeScalars)
        let definitions = referenceLabels(all)
        var out = Scalars()
        out.reserveCapacity(all.count + 64)
        var prose = Scalars()

        var fence: Fence?
        var previousBlank = true
        var inIndentedCode = false
        /// Column where the current list item's text starts, 0 outside a list; code in it is indented 4 more.
        var itemIndent = 0
        for line in splitLinesKeepingEnds(all) {
            let blank = isBlank(line)
            let indent = blank ? 0 : leadingIndent(line)
            if let open = fence, blank || indent >= open.itemIndent {
                out.append(contentsOf: line)
                if open.closes(line) { fence = nil }
                previousBlank = false
                continue
            }
            fence = nil
            if let opening = Fence.openedBy(line, itemIndent: itemIndent) {
                flush(&prose, into: &out, sourceCount: sourceCount, definitions: definitions, mapping: mapping)
                out.append(contentsOf: line)
                fence = opening
                itemIndent = Swift.min(itemIndent, indent)
                previousBlank = false
                inIndentedCode = false
                continue
            }
            if !blank && indent >= itemIndent + 4 && (previousBlank || inIndentedCode) {
                flush(&prose, into: &out, sourceCount: sourceCount, definitions: definitions, mapping: mapping)
                out.append(contentsOf: line)
                inIndentedCode = true
                previousBlank = false
                continue
            }
            if !blank {
                inIndentedCode = false
                itemIndent = listItemIndent(line) ?? Swift.min(itemIndent, indent)
            }
            if !blank && definitionLabel(line, from: 0) != nil {
                flush(&prose, into: &out, sourceCount: sourceCount, definitions: definitions, mapping: mapping)
                out.append(contentsOf: line)
            } else {
                prose.append(contentsOf: line)
            }
            previousBlank = blank
        }
        flush(&prose, into: &out, sourceCount: sourceCount, definitions: definitions, mapping: mapping)
        var view = String.UnicodeScalarView()
        view.append(contentsOf: out)
        return String(view)
    }

    private static func flush(_ prose: inout Scalars, into out: inout Scalars, sourceCount: Int,
                              definitions: Set<String>, mapping: (Int) -> String) {
        guard !prose.isEmpty else { return }
        var scanner = InlineScanner(s: prose, sourceCount: sourceCount, definitions: definitions)
        scanner.run(into: &out, mapping: mapping)
        prose.removeAll(keepingCapacity: true)
    }

    private struct InlineScanner {
        let s: Scalars
        let sourceCount: Int
        let definitions: Set<String>
        var i = 0
        var lastCitationEnd = -1

        init(s: Scalars, sourceCount: Int, definitions: Set<String>) {
            self.s = s
            self.sourceCount = sourceCount
            self.definitions = definitions
        }

        mutating func run(into out: inout Scalars, mapping: (Int) -> String) {
            while i < s.count {
                switch s[i] {
                case "\\": copy(Swift.min(i + 2, s.count), &out)
                case "`": codeSpan(&out)
                case "<": autolink(&out)
                case "[": bracket(&out, mapping: mapping)
                default: copy(i + 1, &out)
                }
            }
        }

        private mutating func copy(_ end: Int, _ out: inout Scalars) {
            out.append(contentsOf: s[i..<end])
            i = end
        }

        private mutating func codeSpan(_ out: inout Scalars) {
            var run = i
            while run < s.count && s[run] == "`" { run += 1 }
            let length = run - i
            var j = run
            while j < s.count {
                let c = s[j]
                // A code span ends with its paragraph (as in the Markdown parser).
                if c == "\n", j + 1 < s.count, s[j + 1] == "\n" || s[j + 1] == "\r" { break }
                guard c == "`" else {
                    j += 1
                    continue
                }
                var closeEnd = j
                while closeEnd < s.count && s[closeEnd] == "`" { closeEnd += 1 }
                if closeEnd - j == length {
                    copy(closeEnd, &out)
                    return
                }
                j = closeEnd
            }
            // No closing run: the backticks are literal text.
            copy(run, &out)
        }

        private mutating func autolink(_ out: inout Scalars) {
            if let end = autolinkEnd(s, at: i) { copy(end, &out) } else { copy(i + 1, &out) }
        }

        private mutating func bracket(_ out: inout Scalars, mapping: (Int) -> String) {
            if let marker = markerAt(i), convertCitation(marker, &out, mapping: mapping) { return }

            // Not a citation: copy whole links verbatim so markers inside them stay untouched.
            let close = matchingClose(i, "[", "]")
            if close >= 0, close + 1 < s.count {
                let next = s[close + 1]
                if next == "(" {
                    let end = matchingClose(close + 1, "(", ")")
                    if end >= 0 {
                        copy(end + 1, &out)
                        return
                    }
                } else if next == "[" {
                    let end = matchingClose(close + 1, "[", "]")
                    if end >= 0 {
                        copy(end + 1, &out)
                        return
                    }
                }
            }
            copy(i + 1, &out)
        }

        /// `\[\s*(\d{1,3}(?:\s*,\s*\d{1,3})*)\s*]` at `start`: the end index and the label (group 1).
        private func markerAt(_ start: Int) -> (end: Int, label: String)? {
            var j = start + 1
            func skipSpace() { while j < s.count && isRegexSpace(s[j]) { j += 1 } }
            func digits() -> Bool {
                let begin = j
                while j < s.count && isDigit(s[j]) && j - begin < 3 { j += 1 }
                return j > begin && !(j < s.count && isDigit(s[j]))
            }
            skipSpace()
            let labelStart = j
            guard digits() else { return nil }
            var labelEnd = j
            while true {
                let save = j
                skipSpace()
                if j < s.count && s[j] == "," {
                    j += 1
                    skipSpace()
                    if digits() {
                        labelEnd = j
                        continue
                    }
                    return nil
                }
                j = save
                break
            }
            skipSpace()
            guard j < s.count, s[j] == "]" else { return nil }
            return (j + 1, string(s[labelStart..<labelEnd]))
        }

        private mutating func convertCitation(_ marker: (end: Int, label: String), _ out: inout Scalars,
                                              mapping: (Int) -> String) -> Bool {
            let end = marker.end
            let next: Unicode.Scalar? = end < s.count ? s[end] : nil
            // `[1](url)` is a link. (`[1]: url` definitions never get here: their lines are copied verbatim.)
            if next == "(" { return false }
            if definitions.contains(normalize(marker.label)) { return false }
            if next == "[" {
                let labelEnd = matchingClose(end, "[", "]")
                if labelEnd >= 0 && definitions.contains(normalize(string(s[(end + 1)..<labelEnd]))) { return false }
            }
            if i > 0 && s[i - 1] == "]" && lastCitationEnd != i { return false }
            if i > 0 && s[i - 1] == "!" { return false }

            var numbers: [Int] = []
            for part in marker.label.split(separator: ",") {
                guard let n = Int(part.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
                numbers.append(n)
            }
            if numbers.contains(where: { $0 < 1 || $0 > sourceCount }) { return false }

            let before = out.count
            for n in numbers { out.append(contentsOf: mapping(n).unicodeScalars) }
            // A removed marker takes the space in front of it along: "fact [3]." becomes "fact."
            if out.count == before && out.last == " " { out.removeLast() }
            i = end
            lastCitationEnd = end
            return true
        }

        /// Index of the bracket closing the one at `open`, or -1 (stops at a paragraph break).
        private func matchingClose(_ open: Int, _ openChar: Unicode.Scalar, _ closeChar: Unicode.Scalar) -> Int {
            var depth = 0
            var j = open
            while j < s.count {
                let c = s[j]
                if c == "\\" {
                    j += 1
                } else if c == openChar {
                    depth += 1
                } else if c == closeChar {
                    depth -= 1
                    if depth == 0 { return j }
                } else if c == "\n", j + 1 < s.count, s[j + 1] == "\n" || s[j + 1] == "\r" {
                    return -1
                }
                j += 1
            }
            return -1
        }
    }

    private struct Fence {
        let char: Unicode.Scalar
        let length: Int
        let indent: Int
        /// Column its list item's text starts at (0 outside a list): a line left of it leaves the item and ends the fence.
        let itemIndent: Int

        func closes(_ line: Scalars) -> Bool {
            var trimmed = line[...]
            while let last = trimmed.last, last == "\n" || last == "\r" { trimmed = trimmed.dropLast() }
            if leadingIndent(trimmed) > indent + 3 { return false }
            let body = trimmed.drop { $0 == " " || $0 == "\t" }
            let run = body.prefix { $0 == char }.count
            return run >= length && isBlank(body.dropFirst(run))
        }

        static func openedBy(_ line: Scalars, itemIndent: Int) -> Fence? {
            let indent = leadingIndent(line[...])
            if indent > itemIndent + 3 { return nil }
            let body = line.drop { $0 == " " || $0 == "\t" }
            guard let first = body.first, first == "`" || first == "~" else { return nil }
            let run = body.prefix { $0 == first }.count
            if run < 3 { return nil }
            // A backtick fence's info string may not contain backticks.
            if first == "`" && body.dropFirst(run).contains("`") { return nil }
            return Fence(char: first, length: run, indent: indent, itemIndent: indent >= itemIndent ? itemIndent : 0)
        }
    }

    // MARK: - Line helpers

    /// `^ {0,3}\[([^\]]+)]:` at `from`: the label.
    private static func definitionLabel(_ s: Scalars, from: Int) -> String? {
        var j = from
        var spaces = 0
        while j < s.count && s[j] == " " && spaces < 3 { j += 1; spaces += 1 }
        guard j < s.count, s[j] == "[" else { return nil }
        let labelStart = j + 1
        var k = labelStart
        while k < s.count && s[k] != "]" { k += 1 }
        guard k > labelStart, k + 1 < s.count, s[k + 1] == ":" else { return nil }
        return string(s[labelStart..<k])
    }

    private static func referenceLabels(_ all: Scalars) -> Set<String> {
        var labels = Set<String>()
        var start = 0
        while start < all.count {
            if let label = definitionLabel(all, from: start) { labels.insert(normalize(label)) }
            guard let nl = all[start...].firstIndex(of: "\n") else { break }
            start = nl + 1
        }
        return labels
    }

    /// `[ \t]*(?:[-*+]|\d{1,9}[.)])(?:[ \t]{1,4}|\s|$)`: the column where the text of the list item
    /// `line` opens starts, with tab stops every 4; nil when it opens none.
    private static func listItemIndent(_ line: Scalars) -> Int? {
        var j = 0
        while j < line.count && (line[j] == " " || line[j] == "\t") { j += 1 }
        guard j < line.count else { return nil }
        if line[j] == "-" || line[j] == "*" || line[j] == "+" {
            j += 1
        } else {
            let begin = j
            while j < line.count && isDigit(line[j]) && j - begin < 9 { j += 1 }
            guard j > begin, j < line.count, line[j] == "." || line[j] == ")" else { return nil }
            j += 1
        }
        guard j >= line.count || isRegexSpace(line[j]) else { return nil }
        let markerEnd = j
        while j < line.count && j - markerEnd < 4 && (line[j] == " " || line[j] == "\t") { j += 1 }
        return line[..<j].reduce(0) { width, c in width + (c == "\t" ? 4 - width % 4 : 1) }
    }

    private static func splitLinesKeepingEnds(_ all: Scalars) -> [Scalars] {
        var lines: [Scalars] = []
        var start = 0
        while start < all.count {
            let end = all[start...].firstIndex(of: "\n").map { $0 + 1 } ?? all.count
            lines.append(Array(all[start..<end]))
            start = end
        }
        return lines
    }

    private static func normalize(_ label: String) -> String { markdownLabelKey(label) }

    private static func string<C: Collection>(_ scalars: C) -> String where C.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    private static func isBlank<C: Collection>(_ scalars: C) -> Bool where C.Element == Unicode.Scalar {
        scalars.allSatisfy { $0.properties.isWhitespace }
    }

    private static func leadingIndent<C: Collection>(_ scalars: C) -> Int where C.Element == Unicode.Scalar {
        var width = 0
        for c in scalars {
            if c == " " { width += 1 } else if c == "\t" { width += 4 - width % 4 } else { return width }
        }
        return width
    }

    private static func leadingIndent(_ line: Scalars) -> Int { leadingIndent(line[...]) }

    private static func isDigit(_ c: Unicode.Scalar) -> Bool { c >= "0" && c <= "9" }

    /// Java's `\s`: space, tab, newline, vertical tab, form feed, carriage return.
    private static func isRegexSpace(_ c: Unicode.Scalar) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\u{0B}" || c == "\u{0C}" || c == "\r"
    }

    /// `<[A-Za-z][A-Za-z0-9+.\-]{1,31}:[^\s<>]*>` at `start`: the index after `>`.
    private static func autolinkEnd(_ s: Scalars, at start: Int) -> Int? {
        var j = start + 1
        guard j < s.count, isASCIILetter(s[j]) else { return nil }
        j += 1
        let schemeRest = j
        while j < s.count && (isASCIILetter(s[j]) || isDigit(s[j]) || s[j] == "+" || s[j] == "." || s[j] == "-") { j += 1 }
        let restCount = j - schemeRest
        guard restCount >= 1, restCount <= 31, j < s.count, s[j] == ":" else { return nil }
        j += 1
        while j < s.count && !isRegexSpace(s[j]) && s[j] != "<" && s[j] != ">" { j += 1 }
        guard j < s.count, s[j] == ">" else { return nil }
        return j + 1
    }

    private static func isASCIILetter(_ c: Unicode.Scalar) -> Bool {
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z")
    }
}
