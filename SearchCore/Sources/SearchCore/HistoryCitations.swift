import Foundation

/// Removes the app's citation markers (`[1]`, `[1, 2]`, adjacent `[1][2]`) from an earlier answer
/// before it is sent back to a provider as conversation history. Markers parse as unresolved
/// reference links in Markdown; real links (inline, or reference links with a definition), link
/// definitions, code spans and code blocks keep their original text, as does a marker naming a
/// number outside `1...sourceCount`. A space left before a removed marker is dropped when the marker
/// ended the line or was followed by whitespace or punctuation.
public enum HistoryCitations {
    public static func strip(_ answer: String, sourceCount: Int) -> String {
        guard sourceCount > 0, answer.contains("[") else { return answer }
        let chars = Array(answer)
        let n = chars.count
        let (skip, definitions) = blockStructure(chars)

        var result = ""
        var copied = 0

        func isDefined(_ s: Int, _ e: Int) -> Bool {
            definitions.contains(normalizedLabel(String(chars[(s + 1)..<(e - 1)])))
        }

        func removeMarker(_ s: Int, _ e: Int) {
            guard let numbers = markerNumbers(chars[(s + 1)..<(e - 1)]), !isDefined(s, e),
                  numbers.allSatisfy({ (1...sourceCount).contains($0) }) else { return }
            result.append(contentsOf: chars[copied..<s])
            let next: Character? = e < n ? chars[e] : nil
            if result.hasSuffix(" "), next.map({ $0.isWhitespace || ".,;:!?".contains($0) }) ?? true {
                result.removeLast()
            }
            copied = e
        }

        /// Index of the `]` closing the `[` at `open`, staying inside one paragraph of inline text.
        func closingBracket(_ open: Int) -> Int? {
            var depth = 0
            var i = open
            while i < n {
                if skip[i] { return nil }
                let c = chars[i]
                if c == "\\" { i += 2; continue }
                if c.isNewline, i + 1 < n, chars[i + 1].isNewline { return nil }
                if c == "[" { depth += 1 }
                if c == "]" {
                    depth -= 1
                    if depth == 0 { return i }
                }
                i += 1
            }
            return nil
        }

        /// Index of the `)` closing the `(` at `open` of an inline link destination.
        func closingParen(_ open: Int) -> Int? {
            var depth = 0
            var i = open
            while i < n {
                if skip[i] { return nil }
                let c = chars[i]
                if c == "\\" { i += 2; continue }
                if c.isNewline, i + 1 < n, chars[i + 1].isNewline { return nil }
                if c == "(" { depth += 1 }
                if c == ")" {
                    depth -= 1
                    if depth == 0 { return i }
                }
                i += 1
            }
            return nil
        }

        /// End (exclusive) of an inline link or image whose text starts at the `[` at `open`.
        func inlineLinkEnd(_ open: Int) -> Int? {
            guard let close = closingBracket(open), close + 1 < n, chars[close + 1] == "(",
                  let paren = closingParen(close + 1) else { return nil }
            return paren + 1
        }

        var i = 0
        while i < n {
            if skip[i] { i += 1; continue }
            switch chars[i] {
            case "\\":
                i += 2
            case "`":
                var run = 0
                while i + run < n, chars[i + run] == "`" { run += 1 }
                if let close = closingBacktickRun(chars, skip, from: i + run, length: run) {
                    i = close + run
                } else {
                    i += run
                }
            case "!":
                if i + 1 < n, chars[i + 1] == "[", let end = inlineLinkEnd(i + 1) { i = end } else { i += 1 }
            case "[":
                guard let close = closingBracket(i) else { i += 1; continue }
                let after = close + 1
                if after < n, chars[after] == "(", let paren = closingParen(after) {
                    i = paren + 1 // An inline link: its text and destination stay as they are.
                    continue
                }
                if after < n, chars[after] == "[", let close2 = closingBracket(after) {
                    // Adjacent citations [1][2] read as one reference link unless [2] has a definition.
                    if !isDefined(after, close2 + 1),
                       markerNumbers(chars[(i + 1)..<close]) != nil,
                       markerNumbers(chars[(after + 1)..<close2]) != nil {
                        removeMarker(i, close + 1)
                        removeMarker(after, close2 + 1)
                    }
                    i = close2 + 1
                    continue
                }
                removeMarker(i, close + 1)
                i = close + 1
            default:
                i += 1
            }
        }
        guard copied > 0 else { return answer }
        result.append(contentsOf: chars[copied..<n])
        return result
    }

    /// The numbers of a marker's inner text ("1", "1, 2"); nil when it is not a marker.
    private static func markerNumbers(_ inner: ArraySlice<Character>) -> [Int]? {
        guard let first = inner.first, let last = inner.last, first.isASCIIDigit, last.isASCIIDigit else { return nil }
        var numbers: [Int] = []
        for part in String(inner).split(separator: ",", omittingEmptySubsequences: false) {
            let digits = part.trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigit) else { return nil }
            numbers.append(Int(digits) ?? 0)
        }
        return numbers
    }

    private static func normalizedLabel(_ label: String) -> String {
        label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Start of a run of exactly `length` backticks after `from` closing a code span, or nil.
    private static func closingBacktickRun(_ chars: [Character], _ skip: [Bool], from: Int, length: Int) -> Int? {
        var i = from
        while i < chars.count {
            if skip[i] { return nil }
            if chars[i] == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                if run == length { return i }
                i += run
            } else {
                if chars[i].isNewline, i + 1 < chars.count, chars[i + 1].isNewline { return nil }
                i += 1
            }
        }
        return nil
    }

    /// Characters inside code blocks and link definitions (never touched), and the defined labels.
    private static func blockStructure(_ chars: [Character]) -> (skip: [Bool], definitions: Set<String>) {
        var skip = [Bool](repeating: false, count: chars.count)
        var definitions = Set<String>()
        var fence: (char: Character, length: Int)?
        var previousBlank = true
        var previousIndentedCode = false
        var start = 0
        while start < chars.count {
            var end = start
            while end < chars.count, !chars[end].isNewline { end += 1 }
            let line = chars[start..<end]
            let lineEnd = min(end + 1, chars.count) // The newline goes with its line.
            let indent = indentWidth(line)
            let text = line.drop(while: { $0 == " " })
            let blank = line.allSatisfy(\.isWhitespace)
            var excluded = false
            var indentedCode = false

            if let open = fence {
                excluded = true
                let run = text.prefix(while: { $0 == open.char }).count
                if indent <= 3, run >= open.length, text.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
            } else if indent <= 3, let first = text.first, first == "`" || first == "~",
                      case let run = text.prefix(while: { $0 == first }).count, run >= 3,
                      first == "~" || !text.dropFirst(run).contains("`") {
                fence = (first, run)
                excluded = true
            } else if !blank, indent >= 4, previousBlank || previousIndentedCode {
                excluded = true
                indentedCode = true
            } else if indent <= 3, text.first == "[",
                      let close = text.firstIndex(of: "]"), close > text.startIndex + 1,
                      text.index(after: close) < text.endIndex, text[text.index(after: close)] == ":" {
                definitions.insert(normalizedLabel(String(text[text.index(after: text.startIndex)..<close])))
                excluded = true
            }
            if excluded { for k in start..<lineEnd { skip[k] = true } }
            previousBlank = blank
            previousIndentedCode = indentedCode || (previousIndentedCode && blank)
            start = lineEnd
        }
        return (skip, definitions)
    }

    private static func indentWidth(_ line: ArraySlice<Character>) -> Int {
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
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
