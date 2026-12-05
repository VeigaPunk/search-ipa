import Foundation

/// Inline Markdown: backslash escapes, code spans, `*`/`_` emphasis and strong emphasis, `~~`
/// strikethrough, inline / full / collapsed / shortcut reference links, `<scheme:…>` autolinks,
/// bare `http(s)://` and `www.` links, soft and hard line breaks. Images are dropped. A link to
/// `citation:n` becomes `InlineRun.citation(n)` when `n` is in `1...sourceCount`.
struct InlineParser {
    let definitions: [String: String]
    let sourceCount: Int

    func parse(_ text: String) -> [InlineRun] {
        let s = Array(text)
        var out = RunBuilder()
        parse(s, 0, s.count, style: .plain, into: &out)
        return out.finish()
    }

    private func parse(_ s: [Character], _ from: Int, _ to: Int, style: InlineStyle, into out: inout RunBuilder) {
        var i = from
        while i < to {
            let c = s[i]
            switch c {
            case "\\":
                if i + 1 < to, s[i + 1] == "\n" {
                    out.lineBreak(style)
                    i += 2
                    i = Self.skipSpaces(s, i, to)
                } else if i + 1 < to, Self.isASCIIPunctuation(s[i + 1]) {
                    out.append(s[i + 1], style)
                    i += 2
                } else {
                    out.append(c, style)
                    i += 1
                }
            case "`":
                let open = Self.runEnd(s, i, to, "`")
                let length = open - i
                if let close = Self.closingBackticks(s, open, to, length: length) {
                    var code = style
                    code.code = true
                    out.append(Self.codeContent(s[open..<close]), code)
                    i = close + length
                } else {
                    out.append(String(s[i..<open]), style)
                    i = open
                }
            case "!" where style.link == nil && i + 1 < to && s[i + 1] == "[":
                if let link = parseLink(s, i + 1, to) {
                    // Images are never fetched: answers are third-party text.
                    i = link.end
                } else {
                    out.append(c, style)
                    i += 1
                }
            case "[" where style.link == nil:
                guard let link = parseLink(s, i, to) else {
                    out.append(c, style)
                    i += 1
                    break
                }
                if let number = Citations.numberOf(link.destination) {
                    if number >= 1 && number <= sourceCount {
                        out.citation(number)
                    } else {
                        parse(s, link.textStart, link.textEnd, style: style, into: &out)
                    }
                } else {
                    var linked = style
                    linked.link = link.destination.isEmpty ? nil : link.destination
                    parse(s, link.textStart, link.textEnd, style: linked, into: &out)
                }
                i = link.end
            case "<" where style.link == nil:
                if let auto = Self.autolink(s, i, to) {
                    var linked = style
                    linked.link = auto.url
                    out.append(auto.url, linked)
                    i = auto.end
                } else {
                    out.append(c, style)
                    i += 1
                }
            case "*", "_", "~":
                if let span = emphasis(s, i, to) {
                    var inner = style
                    switch (c, span.length) {
                    case ("~", _): inner.strikethrough = true
                    case (_, 1): inner.italic = true
                    case (_, 2): inner.bold = true
                    default:
                        inner.bold = true
                        inner.italic = true
                    }
                    parse(s, span.contentStart, span.contentEnd, style: inner, into: &out)
                    i = span.end
                } else {
                    let end = Self.runEnd(s, i, to, c)
                    out.append(String(s[i..<end]), style)
                    i = end
                }
            case "\n":
                let removed = out.trimTrailingSpaces()
                if removed >= 2 { out.lineBreak(style) } else { out.append(" ", style) }
                i = Self.skipSpaces(s, i + 1, to)
            default:
                if style.link == nil, Self.canStartBareLink(s, i), let bare = Self.bareLink(s, i, to) {
                    var linked = style
                    linked.link = bare.url
                    out.append(bare.text, linked)
                    i = bare.end
                } else {
                    out.append(c, style)
                    i += 1
                }
            }
        }
    }

    // MARK: - Emphasis

    /// The emphasis span opened by the delimiter run at `i`: same character, same run length,
    /// left-flanking opener and right-flanking closer (`_` never intraword; `~` only as `~~`).
    private func emphasis(_ s: [Character], _ i: Int, _ to: Int) -> (contentStart: Int, contentEnd: Int, end: Int, length: Int)? {
        let d = s[i]
        let openEnd = Self.runEnd(s, i, to, d)
        let length = openEnd - i
        if d == "~" {
            guard length == 2 else { return nil }
        } else {
            guard length <= 3 else { return nil }
        }
        guard openEnd < to else { return nil }
        let next = s[openEnd]
        let prev: Character? = i > 0 ? s[i - 1] : nil
        if next.isWhitespace { return nil }
        if Self.isPunctuation(next), let p = prev, !p.isWhitespace, !Self.isPunctuation(p) { return nil }
        if d == "_", let p = prev, p.isLetter || p.isNumber { return nil }

        var k = openEnd
        while k < to {
            let c = s[k]
            if c == "\\" {
                k += 2
                continue
            }
            if c == "`" {
                let run = Self.runEnd(s, k, to, "`")
                if let close = Self.closingBackticks(s, run, to, length: run - k) {
                    k = close + (run - k)
                } else {
                    k = run
                }
                continue
            }
            if c == d {
                let closeEnd = Self.runEnd(s, k, to, d)
                let before = s[k - 1]
                let after: Character? = closeEnd < s.count ? s[closeEnd] : nil
                let rightFlanking = !before.isWhitespace
                    && (!Self.isPunctuation(before) || after == nil || after!.isWhitespace || Self.isPunctuation(after!))
                let intraword = d == "_" && (after.map { $0.isLetter || $0.isNumber } ?? false)
                if closeEnd - k == length && k > openEnd && rightFlanking && !intraword {
                    return (openEnd, k, closeEnd, length)
                }
                k = closeEnd
                continue
            }
            k += 1
        }
        return nil
    }

    // MARK: - Links

    private func parseLink(_ s: [Character], _ open: Int, _ to: Int) -> (textStart: Int, textEnd: Int, destination: String, end: Int)? {
        var depth = 0
        var k = open
        var close = -1
        while k < to {
            let c = s[k]
            if c == "\\" {
                k += 2
                continue
            }
            if c == "`" {
                let run = Self.runEnd(s, k, to, "`")
                if let end = Self.closingBackticks(s, run, to, length: run - k) {
                    k = end + (run - k)
                } else {
                    k = run
                }
                continue
            }
            if c == "[" {
                depth += 1
            } else if c == "]" {
                depth -= 1
                if depth == 0 {
                    close = k
                    break
                }
            }
            k += 1
        }
        guard close >= 0 else { return nil }
        let textStart = open + 1
        let textEnd = close
        if close + 1 < to, s[close + 1] == "(", let inline = Self.inlineDestination(s, close + 2, to) {
            return (textStart, textEnd, inline.destination, inline.end)
        }
        guard !definitions.isEmpty else { return nil }
        if close + 1 < to, s[close + 1] == "[" {
            var m = close + 2
            while m < to && s[m] != "]" && s[m] != "[" { m += 1 }
            if m < to, s[m] == "]" {
                let label = String(s[(close + 2)..<m])
                let key = markdownLabelKey(label.isEmpty ? String(s[textStart..<textEnd]) : label)
                if let destination = definitions[key] { return (textStart, textEnd, destination, m + 1) }
            }
        }
        if let destination = definitions[markdownLabelKey(String(s[textStart..<textEnd]))] {
            return (textStart, textEnd, destination, close + 1)
        }
        return nil
    }

    /// `(destination "title")` after `](`, starting at `start`: the destination and the index after `)`.
    private static func inlineDestination(_ s: [Character], _ start: Int, _ to: Int) -> (destination: String, end: Int)? {
        var k = skipWhitespace(s, start, to)
        var destination = ""
        if k < to && s[k] == "<" {
            k += 1
            while k < to && s[k] != ">" && s[k] != "\n" {
                if s[k] == "\\", k + 1 < to, isASCIIPunctuation(s[k + 1]) {
                    destination.append(s[k + 1])
                    k += 2
                    continue
                }
                destination.append(s[k])
                k += 1
            }
            guard k < to, s[k] == ">" else { return nil }
            k += 1
        } else {
            var parens = 0
            while k < to {
                let c = s[k]
                if c.isWhitespace { break }
                if c == "\\", k + 1 < to, isASCIIPunctuation(s[k + 1]) {
                    destination.append(s[k + 1])
                    k += 2
                    continue
                }
                if c == "(" {
                    parens += 1
                } else if c == ")" {
                    if parens == 0 { break }
                    parens -= 1
                }
                destination.append(c)
                k += 1
            }
        }
        k = skipWhitespace(s, k, to)
        if k < to, s[k] == "\"" || s[k] == "'" || s[k] == "(" {
            let closeChar: Character = s[k] == "(" ? ")" : s[k]
            k += 1
            while k < to && s[k] != closeChar {
                if s[k] == "\\" { k += 1 }
                k += 1
            }
            guard k < to else { return nil }
            k = skipWhitespace(s, k + 1, to)
        }
        guard k < to, s[k] == ")" else { return nil }
        return (destination, k + 1)
    }

    /// `<scheme:…>` (CommonMark URI autolink).
    private static func autolink(_ s: [Character], _ i: Int, _ to: Int) -> (url: String, end: Int)? {
        var k = i + 1
        let schemeStart = k
        while k < to, s[k].isASCII, s[k].isLetter || s[k].isNumber || s[k] == "+" || s[k] == "." || s[k] == "-" { k += 1 }
        let schemeLength = k - schemeStart
        guard schemeLength >= 2, schemeLength <= 32, s[schemeStart].isLetter, k < to, s[k] == ":" else { return nil }
        while k < to, s[k] != ">", s[k] != "<", !s[k].isWhitespace { k += 1 }
        guard k < to, s[k] == ">" else { return nil }
        return (String(s[(i + 1)..<k]), k + 1)
    }

    private static func canStartBareLink(_ s: [Character], _ i: Int) -> Bool {
        let c = s[i]
        guard c == "h" || c == "H" || c == "w" || c == "W" else { return false }
        guard i > 0 else { return true }
        let prev = s[i - 1]
        return prev.isWhitespace || "*_~(\"'".contains(prev)
    }

    /// A bare `http://`, `https://` or `www.` link (GFM extended autolink); trailing punctuation
    /// and an unbalanced closing parenthesis are left out. Brackets end it so a citation that
    /// follows a URL stays a citation.
    private static func bareLink(_ s: [Character], _ i: Int, _ to: Int) -> (text: String, url: String, end: Int)? {
        let prefixes = ["https://", "http://", "www."]
        guard let prefix = prefixes.first(where: { hasPrefix(s, i, to, $0) }) else { return nil }
        var end = i
        while end < to, !s[end].isWhitespace, s[end] != "<", s[end] != "[", s[end] != "]" { end += 1 }
        while end > i {
            let last = s[end - 1]
            if "?!.,:*_~'\";".contains(last) {
                end -= 1
            } else if last == ")" {
                let slice = s[i..<end]
                if slice.filter({ $0 == ")" }).count > slice.filter({ $0 == "(" }).count { end -= 1 } else { break }
            } else {
                break
            }
        }
        guard end - i > prefix.count else { return nil }
        let text = String(s[i..<end])
        if prefix == "www." {
            guard text.dropFirst(4).contains(".") else { return nil }
            return (text, "http://" + text, end)
        }
        return (text, text, end)
    }

    // MARK: - Helpers

    private static func hasPrefix(_ s: [Character], _ i: Int, _ to: Int, _ prefix: String) -> Bool {
        var k = i
        for p in prefix {
            guard k < to, s[k].lowercased() == String(p) else { return false }
            k += 1
        }
        return true
    }

    private static func runEnd(_ s: [Character], _ i: Int, _ to: Int, _ c: Character) -> Int {
        var k = i
        while k < to && s[k] == c { k += 1 }
        return k
    }

    /// Start of the backtick run of exactly `length` closing a code span whose content starts at `start`.
    private static func closingBackticks(_ s: [Character], _ start: Int, _ to: Int, length: Int) -> Int? {
        var k = start
        while k < to {
            if s[k] == "`" {
                let end = runEnd(s, k, to, "`")
                if end - k == length { return k }
                k = end
            } else {
                k += 1
            }
        }
        return nil
    }

    private static func codeContent(_ slice: ArraySlice<Character>) -> String {
        var text = String(slice.map { $0 == "\n" ? " " : $0 })
        if text.count >= 2, text.first == " ", text.last == " ", text.contains(where: { $0 != " " }) {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    private static func skipSpaces(_ s: [Character], _ i: Int, _ to: Int) -> Int {
        var k = i
        while k < to && (s[k] == " " || s[k] == "\t") { k += 1 }
        return k
    }

    private static func skipWhitespace(_ s: [Character], _ i: Int, _ to: Int) -> Int {
        var k = i
        while k < to && s[k].isWhitespace { k += 1 }
        return k
    }

    private static func isASCIIPunctuation(_ c: Character) -> Bool {
        c.isASCII && "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~".contains(c)
    }

    private static func isPunctuation(_ c: Character) -> Bool { c.isPunctuation || c.isSymbol }
}

/// Collects styled text into runs, merging neighbours of the same style.
private struct RunBuilder {
    private var runs: [InlineRun] = []
    private var text = ""
    private var style = InlineStyle.plain

    mutating func append(_ string: String, _ newStyle: InlineStyle) {
        guard !string.isEmpty else { return }
        if newStyle != style {
            flush()
            style = newStyle
        }
        text += string
    }

    mutating func append(_ c: Character, _ newStyle: InlineStyle) {
        if newStyle != style {
            flush()
            style = newStyle
        }
        text.append(c)
    }

    mutating func lineBreak(_ style: InlineStyle) { append("\n", style) }

    mutating func citation(_ number: Int) {
        flush()
        runs.append(.citation(number))
    }

    /// Removes the spaces ending the text so far; returns how many there were.
    mutating func trimTrailingSpaces() -> Int {
        flush()
        guard case let .text(last, lastStyle)? = runs.last else { return 0 }
        let kept = last.reversed().drop { $0 == " " }
        let removed = last.count - kept.count
        guard removed > 0 else { return 0 }
        runs.removeLast()
        if !kept.isEmpty { runs.append(.text(String(kept.reversed()), lastStyle)) }
        return removed
    }

    mutating func finish() -> [InlineRun] {
        flush()
        return runs
    }

    private mutating func flush() {
        guard !text.isEmpty else { return }
        if case let .text(previous, previousStyle)? = runs.last, previousStyle == style {
            runs[runs.count - 1] = .text(previous + text, style)
        } else {
            runs.append(.text(text, style))
        }
        text = ""
    }
}
