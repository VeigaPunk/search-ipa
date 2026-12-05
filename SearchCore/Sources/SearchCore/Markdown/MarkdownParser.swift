import Foundation

/// Reference-label key: whitespace runs collapse to one space, case folded (CommonMark label matching).
func markdownLabelKey(_ label: String) -> String {
    label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
}

/// Block structure: ATX and setext headings, paragraphs, bullet and ordered lists (nested through
/// item indentation), fenced and indented code, block quotes, GFM pipe tables, thematic breaks and
/// reference definitions. Partial input (a streaming answer) parses too: an unclosed fence runs to
/// the end.
struct MarkdownParser {
    typealias Line = [Character]

    private let lines: [Line]
    private let inline: InlineParser

    init(_ markdown: String, sourceCount: Int) {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { Self.expandLeadingTabs(Array($0)) }
        self.lines = lines
        inline = InlineParser(definitions: Self.collectDefinitions(lines), sourceCount: sourceCount)
    }

    func parse() -> [MarkdownBlock] { parseBlocks(lines).blocks }

    /// The top-level blocks with the index of the line each one starts on.
    func parseTopLevel() -> (blocks: [MarkdownBlock], starts: [Int]) { parseBlocks(lines) }

    // MARK: - Blocks

    private func parseBlocks(_ lines: [Line]) -> (blocks: [MarkdownBlock], starts: [Int]) {
        var blocks: [MarkdownBlock] = []
        var starts: [Int] = []
        var paragraph: [Line] = []
        var paragraphStart = 0
        var i = 0

        func add(_ block: MarkdownBlock, _ start: Int) {
            blocks.append(block)
            starts.append(start)
        }

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            add(.paragraph(inline.parse(Self.paragraphText(paragraph))), paragraphStart)
            paragraph.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let start = i
            if Self.isBlank(line) {
                flushParagraph()
                i += 1
                continue
            }
            if Self.leadingSpaces(line) >= 4 {
                if !paragraph.isEmpty {
                    // A paragraph continuation line, not code.
                    paragraph.append(line)
                    i += 1
                    continue
                }
                var code: [Line] = []
                while i < lines.count, Self.isBlank(lines[i]) || Self.leadingSpaces(lines[i]) >= 4 {
                    code.append(Self.dropSpaces(lines[i], 4))
                    i += 1
                }
                while let last = code.last, Self.isBlank(last) { code.removeLast() }
                add(.code(language: nil, text: code.map { String($0) }.joined(separator: "\n")), start)
                continue
            }
            if let fence = Self.fenceOpen(line) {
                flushParagraph()
                var code: [Line] = []
                i += 1
                while i < lines.count {
                    let current = lines[i]
                    i += 1
                    if Self.fenceCloses(current, fence) { break }
                    code.append(Self.dropSpaces(current, fence.indent))
                }
                add(.code(language: fence.language, text: code.map { String($0) }.joined(separator: "\n")), start)
                continue
            }
            if let heading = Self.atxHeading(line) {
                flushParagraph()
                add(.heading(level: heading.level, content: inline.parse(heading.text)), start)
                i += 1
                continue
            }
            if !paragraph.isEmpty, let level = Self.setextLevel(line) {
                add(.heading(level: level, content: inline.parse(Self.paragraphText(paragraph))), paragraphStart)
                paragraph.removeAll()
                i += 1
                continue
            }
            if Self.isThematicBreak(line) {
                flushParagraph()
                add(.thematicBreak, start)
                i += 1
                continue
            }
            if Self.quoteContent(line) != nil {
                flushParagraph()
                var inner: [Line] = []
                var lazyAllowed = false
                while i < lines.count {
                    let current = lines[i]
                    if let content = Self.quoteContent(current) {
                        inner.append(content)
                        lazyAllowed = !Self.isBlank(content)
                    } else if lazyAllowed && !Self.isBlank(current) && !Self.startsBlock(current) {
                        inner.append(current)
                    } else {
                        break
                    }
                    i += 1
                }
                add(.quote(parseBlocks(inner).blocks), start)
                continue
            }
            if let marker = Self.listMarker(line),
               paragraph.isEmpty || (!marker.isEmpty && (!marker.ordered || marker.number == 1)) {
                flushParagraph()
                let list = parseList(lines, from: i, first: marker)
                add(list.block, start)
                i = list.next
                continue
            }
            if let table = tableAt(lines, i) {
                flushParagraph()
                add(.table(table.table), start)
                i = table.next
                continue
            }
            if paragraph.isEmpty, Self.definition(line) != nil {
                i += 1
                continue
            }
            if paragraph.isEmpty { paragraphStart = i }
            paragraph.append(line)
            i += 1
        }
        flushParagraph()
        return (blocks, starts)
    }

    private func parseList(_ lines: [Line], from start: Int, first: ListMarker) -> (block: MarkdownBlock, next: Int) {
        var items: [[Line]] = []
        var current: [Line] = [first.content]
        var offset = first.contentOffset
        var lastBlank = false
        var i = start + 1
        while i < lines.count {
            let line = lines[i]
            if Self.isBlank(line) {
                current.append([])
                lastBlank = true
                i += 1
                continue
            }
            if Self.leadingSpaces(line) >= offset {
                current.append(Self.dropSpaces(line, offset))
            } else if let marker = Self.listMarker(line), marker.continues(first) {
                items.append(current)
                current = [marker.content]
                offset = marker.contentOffset
            } else if !lastBlank && !Self.startsBlock(line) && tableAt(lines, i) == nil {
                // Lazy continuation of the item's paragraph.
                current.append(Self.dropSpaces(line, offset))
            } else {
                break
            }
            lastBlank = false
            i += 1
        }
        items.append(current)
        let parsed = items.map { item -> MarkdownListItem in
            var item = item
            while let last = item.last, Self.isBlank(last) { item.removeLast() }
            return MarkdownListItem(blocks: parseBlocks(item).blocks)
        }
        return (.list(ordered: first.ordered, start: first.ordered ? first.number : 1, items: parsed), i)
    }

    private func tableAt(_ lines: [Line], _ i: Int) -> (table: MarkdownTable, next: Int)? {
        guard i + 1 < lines.count else { return nil }
        let headerLine = lines[i]
        guard headerLine.contains("|"), Self.leadingSpaces(headerLine) < 4,
              let alignments = Self.delimiterRow(lines[i + 1]) else { return nil }
        let header = Self.splitCells(headerLine)
        guard header.count == alignments.count else { return nil }
        var rows: [[[InlineRun]]] = []
        var j = i + 2
        while j < lines.count, !Self.isBlank(lines[j]), !Self.startsBlock(lines[j]) {
            var cells = Self.splitCells(lines[j])
            if cells.count > header.count { cells.removeLast(cells.count - header.count) }
            while cells.count < header.count { cells.append("") }
            rows.append(cells.map { inline.parse($0) })
            j += 1
        }
        return (MarkdownTable(header: header.map { inline.parse($0) }, alignments: alignments, rows: rows), j)
    }

    // MARK: - Line classification

    private struct Fence {
        let char: Character
        let length: Int
        let indent: Int
        let language: String?
    }

    private struct ListMarker {
        let bullet: Character?
        let number: Int
        let delimiter: Character
        let contentOffset: Int
        let content: Line
        let isEmpty: Bool

        var ordered: Bool { bullet == nil }

        /// Same list type: the same bullet character, or the same ordered delimiter.
        func continues(_ first: ListMarker) -> Bool {
            bullet == first.bullet && (bullet != nil || delimiter == first.delimiter)
        }
    }

    private static func isBlank(_ line: Line) -> Bool { line.allSatisfy { $0.isWhitespace } }

    private static func leadingSpaces(_ line: Line) -> Int {
        var n = 0
        while n < line.count && line[n] == " " { n += 1 }
        return n
    }

    private static func dropSpaces(_ line: Line, _ count: Int) -> Line {
        var n = 0
        while n < count && n < line.count && line[n] == " " { n += 1 }
        return Array(line[n...])
    }

    private static func expandLeadingTabs(_ line: Line) -> Line {
        guard line.contains("\t") else { return line }
        var out: Line = []
        var i = 0
        while i < line.count, line[i] == " " || line[i] == "\t" {
            if line[i] == "\t" {
                out.append(contentsOf: repeatElement(" ", count: 4 - out.count % 4))
            } else {
                out.append(" ")
            }
            i += 1
        }
        out.append(contentsOf: line[i...])
        return out
    }

    private static func paragraphText(_ lines: [Line]) -> String {
        lines.map { line in String(line.drop { $0 == " " || $0 == "\t" }) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func startsBlock(_ line: Line) -> Bool {
        guard leadingSpaces(line) < 4 else { return false }
        if fenceOpen(line) != nil || atxHeading(line) != nil || isThematicBreak(line) || quoteContent(line) != nil { return true }
        if let marker = listMarker(line), !marker.isEmpty { return true }
        return false
    }

    private static func fenceOpen(_ line: Line) -> Fence? {
        let indent = leadingSpaces(line)
        guard indent <= 3, indent < line.count else { return nil }
        let char = line[indent]
        guard char == "`" || char == "~" else { return nil }
        var j = indent
        while j < line.count && line[j] == char { j += 1 }
        let length = j - indent
        guard length >= 3 else { return nil }
        let info = String(line[j...]).trimmingCharacters(in: .whitespaces)
        if char == "`" && info.contains("`") { return nil }
        let language = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return Fence(char: char, length: length, indent: indent, language: language)
    }

    private static func fenceCloses(_ line: Line, _ fence: Fence) -> Bool {
        let indent = leadingSpaces(line)
        guard indent <= 3 else { return false }
        var j = indent
        while j < line.count && line[j] == fence.char { j += 1 }
        return j - indent >= fence.length && isBlank(Array(line[j...]))
    }

    private static func atxHeading(_ line: Line) -> (level: Int, text: String)? {
        let indent = leadingSpaces(line)
        guard indent <= 3 else { return nil }
        var j = indent
        while j < line.count && line[j] == "#" { j += 1 }
        let level = j - indent
        guard (1...6).contains(level), j == line.count || line[j] == " " || line[j] == "\t" else { return nil }
        var content = String(line[j...]).trimmingCharacters(in: .whitespaces)
        // An optional closing sequence of #s, preceded by a space.
        if let lastOther = content.lastIndex(where: { $0 != "#" }) {
            if content.index(after: lastOther) < content.endIndex, content[lastOther] == " " || content[lastOther] == "\t" {
                content = String(content[...lastOther]).trimmingCharacters(in: .whitespaces)
            }
        } else {
            content = ""
        }
        return (level, content)
    }

    private static func setextLevel(_ line: Line) -> Int? {
        guard leadingSpaces(line) <= 3 else { return nil }
        let body = String(line).trimmingCharacters(in: .whitespaces)
        guard let first = body.first, first == "=" || first == "-", body.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    private static func isThematicBreak(_ line: Line) -> Bool {
        guard leadingSpaces(line) <= 3 else { return false }
        let marks = line.filter { $0 != " " && $0 != "\t" }
        guard marks.count >= 3, let first = marks.first, first == "-" || first == "*" || first == "_" else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func quoteContent(_ line: Line) -> Line? {
        let indent = leadingSpaces(line)
        guard indent <= 3, indent < line.count, line[indent] == ">" else { return nil }
        var j = indent + 1
        if j < line.count && line[j] == " " { j += 1 }
        return Array(line[j...])
    }

    private static func listMarker(_ line: Line) -> ListMarker? {
        let indent = leadingSpaces(line)
        guard indent <= 3, indent < line.count else { return nil }
        var j = indent
        var bullet: Character?
        var number = 1
        var delimiter: Character = " "
        if line[j] == "-" || line[j] == "*" || line[j] == "+" {
            bullet = line[j]
            j += 1
        } else {
            let begin = j
            while j < line.count, line[j].isASCII, line[j].isNumber, j - begin < 9 { j += 1 }
            guard j > begin, j < line.count, line[j] == "." || line[j] == ")" else { return nil }
            number = Int(String(line[begin..<j])) ?? 1
            delimiter = line[j]
            j += 1
        }
        let markerEnd = j
        if j < line.count && line[j] != " " && line[j] != "\t" { return nil }
        var spaces = 0
        while j < line.count && line[j] == " " {
            spaces += 1
            j += 1
        }
        let isEmpty = isBlank(Array(line[j...]))
        // Content more than four spaces in is an indented code block starting one space after the marker.
        let offset = (isEmpty || spaces > 4) ? markerEnd + 1 : markerEnd + spaces
        let content: Line = isEmpty ? [] : Array(line[Swift.min(offset, line.count)...])
        return ListMarker(bullet: bullet, number: number, delimiter: delimiter, contentOffset: offset, content: content, isEmpty: isEmpty)
    }

    private static func splitCells(_ line: Line) -> [String] {
        var s = Array(String(line).trimmingCharacters(in: .whitespaces))
        if s.first == "|" { s.removeFirst() }
        if s.last == "|" && !(s.count >= 2 && s[s.count - 2] == "\\") { s.removeLast() }
        var cells: [String] = []
        var current = ""
        var k = 0
        while k < s.count {
            let c = s[k]
            if c == "\\", k + 1 < s.count, s[k + 1] == "|" {
                current.append("|")
                k += 2
                continue
            }
            if c == "|" {
                cells.append(current)
                current = ""
            } else {
                current.append(c)
            }
            k += 1
        }
        cells.append(current)
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func delimiterRow(_ line: Line) -> [TableAlignment]? {
        guard line.contains("|"), leadingSpaces(line) < 4 else { return nil }
        var alignments: [TableAlignment] = []
        for cell in splitCells(line) {
            guard !cell.isEmpty else { return nil }
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":") && cell.count > 1
            let dashes = cell.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return alignments
    }

    // MARK: - Reference definitions

    /// `[label]: destination "optional title"` on one line.
    private static func definition(_ line: Line) -> (label: String, destination: String)? {
        let indent = leadingSpaces(line)
        guard indent <= 3, indent < line.count, line[indent] == "[" else { return nil }
        var j = indent + 1
        var label = ""
        while j < line.count && line[j] != "]" {
            if line[j] == "[" { return nil }
            label.append(line[j])
            j += 1
        }
        guard j + 1 < line.count, line[j + 1] == ":", !label.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        j += 2
        while j < line.count && line[j].isWhitespace { j += 1 }
        guard j < line.count else { return nil }
        var destination = ""
        if line[j] == "<" {
            j += 1
            while j < line.count && line[j] != ">" {
                destination.append(line[j])
                j += 1
            }
            guard j < line.count else { return nil }
            j += 1
        } else {
            while j < line.count && !line[j].isWhitespace {
                destination.append(line[j])
                j += 1
            }
        }
        let rest = String(line[j...]).trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty {
            guard let open = rest.first, let close = rest.last, rest.count >= 2,
                  (open == "\"" && close == "\"") || (open == "'" && close == "'") || (open == "(" && close == ")")
            else { return nil }
        }
        return (label, destination)
    }

    private static func collectDefinitions(_ lines: [Line]) -> [String: String] {
        var definitions: [String: String] = [:]
        var fence: Fence?
        for line in lines {
            if let open = fence {
                if fenceCloses(line, open) { fence = nil }
                continue
            }
            if let opening = fenceOpen(line) {
                fence = opening
                continue
            }
            if let (label, destination) = definition(line) {
                let key = markdownLabelKey(label)
                if definitions[key] == nil { definitions[key] = destination }
            }
        }
        return definitions
    }
}
