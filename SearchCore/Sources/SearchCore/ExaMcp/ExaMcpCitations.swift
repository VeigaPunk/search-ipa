import Foundation

/// Renumbers inline citation markers (`[1]`, `[2, 3]`, `[1][2]`) in an Agent answer, ported from the
/// Android `Citations.renumber`.
///
/// Left untouched: fenced and indented code blocks, inline code spans, escaped brackets, autolinks,
/// markers with a number below 1, and anything that is part of a Markdown link (`[1](url)`,
/// `[text][1]`, `[1]: url`, link text such as `[see [1]](url)`).
enum McpCitations {
    /// Rewrites each `[n]` to `[mapping(n)]`; a marker whose mapping is nil (its source was dropped)
    /// is removed, along with the space in front of it.
    static func renumber(_ markdown: String, mapping: @escaping (Int) -> Int?) -> String {
        guard markdown.contains("[") else { return markdown }
        let definitions = Set(definitionLabel.captures(markdown).map(normalize))
        var out = String.UnicodeScalarView()
        var prose: [Unicode.Scalar] = []
        func flushProse() {
            guard !prose.isEmpty else { return }
            var scanner = InlineScanner(s: prose, definitions: definitions, mapping: mapping)
            scanner.run(into: &out)
            prose.removeAll()
        }

        var fence: Fence?
        var previousBlank = true
        var inIndentedCode = false
        var inList = false
        for line in splitLinesKeepingEnds(Array(markdown.unicodeScalars)) {
            let text = String(String.UnicodeScalarView(line))
            if let open = fence {
                out.append(contentsOf: line)
                if open.closes(line) { fence = nil }
                previousBlank = false
                continue
            }
            if let opening = Fence.openedBy(line) {
                flushProse()
                out.append(contentsOf: line)
                fence = opening
                previousBlank = false
                inIndentedCode = false
                continue
            }
            let blank = line.allSatisfy { $0.properties.isWhitespace }
            let indented = !blank && leadingIndent(line) >= 4
            if indented && !inList && (previousBlank || inIndentedCode) {
                flushProse()
                out.append(contentsOf: line)
                inIndentedCode = true
                previousBlank = false
                continue
            }
            if !blank {
                inIndentedCode = false
                if !indented { inList = listMarker.contains(text) }
            }
            if !blank && definitionLine.contains(text) {
                flushProse()
                out.append(contentsOf: line)
            } else {
                prose.append(contentsOf: line)
            }
            previousBlank = blank
        }
        flushProse()
        return String(out)
    }

    private struct InlineScanner {
        let s: [Unicode.Scalar]
        let definitions: Set<String>
        let mapping: (Int) -> Int?
        var i = 0
        var lastCitationEnd = -1

        init(s: [Unicode.Scalar], definitions: Set<String>, mapping: @escaping (Int) -> Int?) {
            self.s = s
            self.definitions = definitions
            self.mapping = mapping
        }

        mutating func run(into out: inout String.UnicodeScalarView) {
            while i < s.count {
                switch s[i] {
                case "\\": copy(min(i + 2, s.count), &out)
                case "`": codeSpan(&out)
                case "<": autolink(&out)
                case "[": bracket(&out)
                default: copy(i + 1, &out)
                }
            }
        }

        private mutating func copy(_ end: Int, _ out: inout String.UnicodeScalarView) {
            out.append(contentsOf: s[i..<end])
            i = end
        }

        private mutating func codeSpan(_ out: inout String.UnicodeScalarView) {
            var run = i
            while run < s.count && s[run] == "`" { run += 1 }
            let length = run - i
            var search = run
            while search < s.count {
                guard let close = s[search...].firstIndex(of: "`") else { break }
                var closeEnd = close
                while closeEnd < s.count && s[closeEnd] == "`" { closeEnd += 1 }
                if closeEnd - close == length {
                    copy(closeEnd, &out)
                    return
                }
                search = closeEnd
            }
            // No closing run: the backticks are literal text.
            copy(run, &out)
        }

        /// `<scheme:…>` with a 2–32 character scheme.
        private mutating func autolink(_ out: inout String.UnicodeScalarView) {
            var j = i + 1
            func isAlpha(_ c: Unicode.Scalar) -> Bool { ("a"..."z").contains(c) || ("A"..."Z").contains(c) }
            func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }
            guard j < s.count, isAlpha(s[j]) else { return copy(i + 1, &out) }
            j += 1
            var schemeRest = 0
            while j < s.count, isAlpha(s[j]) || isDigit(s[j]) || s[j] == "+" || s[j] == "." || s[j] == "-" {
                j += 1
                schemeRest += 1
            }
            guard (1...31).contains(schemeRest), j < s.count, s[j] == ":" else { return copy(i + 1, &out) }
            j += 1
            while j < s.count, s[j] != ">", s[j] != "<", !s[j].properties.isWhitespace { j += 1 }
            guard j < s.count, s[j] == ">" else { return copy(i + 1, &out) }
            copy(j + 1, &out)
        }

        private mutating func bracket(_ out: inout String.UnicodeScalarView) {
            if let marker = markerAt(i), convertCitation(marker, &out) { return }

            // Not a citation: copy whole links verbatim so markers inside them stay untouched.
            let close = matchingClose(i, "[", "]")
            if close >= 0, close + 1 < s.count {
                let next = s[close + 1]
                if next == "(" {
                    let end = matchingClose(close + 1, "(", ")")
                    if end >= 0 { return copy(end + 1, &out) }
                } else if next == "[" {
                    let end = matchingClose(close + 1, "[", "]")
                    if end >= 0 { return copy(end + 1, &out) }
                }
            }
            copy(i + 1, &out)
        }

        /// `\[\s*(\d{1,3}(?:\s*,\s*\d{1,3})*)\s*]` at `start`: its numbers, label and end.
        private func markerAt(_ start: Int) -> (numbers: [Int], label: String, end: Int)? {
            func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }
            func skipSpace(_ j: inout Int) { while j < s.count, s[j].properties.isWhitespace { j += 1 } }
            func number(_ j: inout Int) -> Int? {
                let begin = j
                while j < s.count, isDigit(s[j]), j - begin < 3 { j += 1 }
                if j == begin || (j < s.count && isDigit(s[j])) { return nil }
                return Int(String(String.UnicodeScalarView(s[begin..<j])))
            }
            guard s[start] == "[" else { return nil }
            var j = start + 1
            skipSpace(&j)
            let labelStart = j
            guard let first = number(&j) else { return nil }
            var numbers = [first]
            var labelEnd = j
            while true {
                var k = j
                skipSpace(&k)
                guard k < s.count, s[k] == "," else { break }
                k += 1
                skipSpace(&k)
                guard let n = number(&k) else { return nil }
                numbers.append(n)
                j = k
                labelEnd = k
            }
            skipSpace(&j)
            guard j < s.count, s[j] == "]" else { return nil }
            return (numbers, String(String.UnicodeScalarView(s[labelStart..<labelEnd])), j + 1)
        }

        private mutating func convertCitation(_ marker: (numbers: [Int], label: String, end: Int),
                                              _ out: inout String.UnicodeScalarView) -> Bool {
            let end = marker.end
            let next: Unicode.Scalar? = end < s.count ? s[end] : nil
            // `[1](url)` is a link. (`[1]: url` definitions never get here: their lines are copied verbatim.)
            if next == "(" { return false }
            if definitions.contains(McpCitations.normalize(marker.label)) { return false }
            if next == "[" {
                let labelEnd = matchingClose(end, "[", "]")
                if labelEnd >= 0 {
                    let label = String(String.UnicodeScalarView(s[(end + 1)..<labelEnd]))
                    if definitions.contains(McpCitations.normalize(label)) { return false }
                }
            }
            if i > 0 && s[i - 1] == "]" && lastCitationEnd != i { return false }
            if i > 0 && s[i - 1] == "!" { return false }
            if marker.numbers.contains(where: { $0 < 1 }) { return false }

            var replacement = ""
            for n in marker.numbers { if let mapped = mapping(n) { replacement += "[\(mapped)]" } }
            if replacement.isEmpty {
                // A removed marker takes the space in front of it along: "fact [3]." becomes "fact."
                if out.last == " " { out.removeLast() }
            } else {
                out.append(contentsOf: replacement.unicodeScalars)
            }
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

        func closes(_ line: [Unicode.Scalar]) -> Bool {
            var trimmed = line
            while let last = trimmed.last, last == "\n" || last == "\r" { trimmed.removeLast() }
            if McpCitations.leadingIndent(trimmed) > 3 { return false }
            let body = trimmed.drop { $0 == " " }
            let run = body.prefix { $0 == char }.count
            return run >= length && body.dropFirst(run).allSatisfy { $0.properties.isWhitespace }
        }

        static func openedBy(_ line: [Unicode.Scalar]) -> Fence? {
            if McpCitations.leadingIndent(line) > 3 { return nil }
            let body = line.drop { $0 == " " }
            guard let char = body.first, char == "`" || char == "~" else { return nil }
            let run = body.prefix { $0 == char }.count
            if run < 3 { return nil }
            // A backtick fence's info string may not contain backticks.
            if char == "`" && body.dropFirst(run).contains("`") { return nil }
            return Fence(char: char, length: run)
        }
    }

    private static let definitionLine = McpRegex(#"^ {0,3}\[[^\]]+\]:"#)
    private static let definitionLabel = McpRegex(#"^ {0,3}\[([^\]]+)\]:"#, options: [.anchorsMatchLines])
    private static let listMarker = McpRegex(#"^ {0,3}(?:[-*+]|\d{1,9}[.)])(?:\s|$)"#)
    private static let spaces = McpRegex(#"\s+"#)

    fileprivate static func normalize(_ label: String) -> String {
        spaces.replace(in: label.trimmingCharacters(in: .whitespacesAndNewlines), with: " ").lowercased()
    }

    fileprivate static func leadingIndent(_ line: [Unicode.Scalar]) -> Int {
        var width = 0
        for c in line {
            switch c {
            case " ": width += 1
            case "\t": width += 4 - width % 4
            default: return width
            }
        }
        return width
    }

    private static func splitLinesKeepingEnds(_ scalars: [Unicode.Scalar]) -> [[Unicode.Scalar]] {
        var lines: [[Unicode.Scalar]] = []
        var start = 0
        while start < scalars.count {
            let end = scalars[start...].firstIndex(of: "\n").map { $0 + 1 } ?? scalars.count
            lines.append(Array(scalars[start..<end]))
            start = end
        }
        return lines
    }
}
