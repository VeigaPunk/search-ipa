import Foundation

/// Character styling of an inline run. `link` is the raw destination (any scheme): the renderer
/// decides what opens (`WebLink`).
public struct InlineStyle: Hashable, Sendable {
    public var bold: Bool
    public var italic: Bool
    public var strikethrough: Bool
    public var code: Bool
    public var link: String?

    public init(bold: Bool = false, italic: Bool = false, strikethrough: Bool = false, code: Bool = false, link: String? = nil) {
        self.bold = bold
        self.italic = italic
        self.strikethrough = strikethrough
        self.code = code
        self.link = link
    }

    public static let plain = InlineStyle()
}

/// A span of inline content. Hard line breaks are `"\n"` inside `.text`.
public enum InlineRun: Hashable, Sendable {
    case text(String, InlineStyle)
    /// A citation marker for `sources[number - 1]`; only numbers within the turn's sources appear.
    case citation(Int)
}

extension Array where Element == InlineRun {
    /// The runs' text without styling; a citation reads as `[n]`.
    public var plainText: String {
        map { run in
            switch run {
            case let .text(text, _): return text
            case let .citation(n): return "[\(n)]"
            }
        }.joined()
    }
}

public enum TableAlignment: String, Hashable, Sendable {
    case leading, center, trailing
}

public struct MarkdownTable: Hashable, Sendable {
    public var header: [[InlineRun]]
    public var alignments: [TableAlignment]
    /// Every row has exactly `header.count` cells.
    public var rows: [[[InlineRun]]]

    public init(header: [[InlineRun]], alignments: [TableAlignment], rows: [[[InlineRun]]]) {
        self.header = header
        self.alignments = alignments
        self.rows = rows
    }
}

public struct MarkdownListItem: Hashable, Sendable {
    public var blocks: [MarkdownBlock]

    public init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }
}

public enum MarkdownBlock: Hashable, Sendable {
    case heading(level: Int, content: [InlineRun])
    case paragraph([InlineRun])
    /// `start` is the first item's number for an ordered list, 1 for a bullet list.
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    /// Fenced or indented code; `language` is the first word of a fence's info string.
    case code(language: String?, text: String)
    case quote([MarkdownBlock])
    case table(MarkdownTable)
    case thematicBreak
}

/// Answer Markdown → blocks for the native renderer (CommonMark + GFM tables, strikethrough and
/// bare-URL autolinks; HTML is kept as text and images are dropped, as answers are third-party text
/// and the app never fetches an image URL found in one).
public enum AnswerMarkdown {
    /// Parses `markdown`. Links whose destination is `citation:n` with `n` in `1...sourceCount` become
    /// `InlineRun.citation(n)`.
    public static func parse(_ markdown: String, sourceCount: Int = 0) -> [MarkdownBlock] {
        MarkdownParser(markdown, sourceCount: sourceCount).parse()
    }

    /// A turn's answer as shown in the thread: a finished answer drops markers whose sources never
    /// arrived, then every valid `[n]` marker becomes a citation (see `Citations.displayable` for a
    /// streaming answer).
    public static func answer(_ answer: String, sourceCount: Int, streaming: Bool) -> [MarkdownBlock] {
        parse(shown(answer, sourceCount: sourceCount, streaming: streaming), sourceCount: sourceCount)
    }

    static func shown(_ answer: String, sourceCount: Int, streaming: Bool) -> String {
        Citations.linkify(Citations.displayable(answer, sourceCount: sourceCount, streaming: streaming), sourceCount: sourceCount)
    }
}

/// `AnswerMarkdown.answer` for one turn, kept between renders. While the answer streams it only
/// grows, so the blocks before the last point where parsing can restart on its own (an empty line
/// followed by a new top-level block, outside any fence) are kept and each update parses only the
/// text after it: a long answer costs the length of its last paragraph per update instead of its
/// whole length. The result always equals `AnswerMarkdown.answer` on the same input. Not thread-safe.
public final class AnswerBlocksCache {
    /// Inputs of the kept blocks.
    private var sourceCount = 0
    private var streaming = false
    /// The start of the answer whose blocks are final, and those blocks.
    private var settled = ""
    private var settledBlocks: [MarkdownBlock] = []
    private var last: (answer: String, sourceCount: Int, streaming: Bool, blocks: [MarkdownBlock])?

    public init() {}

    public func blocks(_ answer: String, sourceCount: Int, streaming: Bool) -> [MarkdownBlock] {
        if let last, last.sourceCount == sourceCount, last.streaming == streaming, last.answer == answer {
            return last.blocks
        }
        let blocks = parse(answer, sourceCount: sourceCount, streaming: streaming)
        last = (answer, sourceCount, streaming, blocks)
        return blocks
    }

    private func parse(_ answer: String, sourceCount: Int, streaming: Bool) -> [MarkdownBlock] {
        if sourceCount != self.sourceCount || streaming != self.streaming || !answer.utf8.starts(with: settled.utf8) {
            self.sourceCount = sourceCount
            self.streaming = streaming
            settled = ""
            settledBlocks = []
        }
        // A finished answer is parsed once, whole; "\r" line ends split lines differently in the two passes.
        guard streaming, !answer.utf8.contains(UInt8(ascii: "\r")) else {
            return AnswerMarkdown.answer(answer, sourceCount: sourceCount, streaming: streaming)
        }
        let tailStart = answer.utf8.index(answer.startIndex, offsetBy: settled.utf8.count)
        let tail = String(answer[tailStart...])
        let lines = Citations.independentLines(tail)
        // Reference definitions apply to the whole text.
        if lines.hasDefinitions {
            settled = ""
            settledBlocks = []
            return AnswerMarkdown.answer(answer, sourceCount: sourceCount, streaming: streaming)
        }
        let shown = AnswerMarkdown.shown(tail, sourceCount: sourceCount, streaming: true)
        let parsed = MarkdownParser(shown, sourceCount: sourceCount).parseTopLevel()
        guard let split = parsed.starts.indices.last(where: { lines.starts[parsed.starts[$0]] != nil }), split > 0,
              let offset = lines.starts[parsed.starts[split]],
              Self.canSettle(tail, shown: shown, upTo: offset, sourceCount: sourceCount) else {
            return settledBlocks + parsed.blocks
        }
        settled = String(answer[..<answer.utf8.index(tailStart, offsetBy: offset)])
        settledBlocks += parsed.blocks[..<split]
        return settledBlocks + parsed.blocks[split...]
    }

    /// Whether the text before `offset` (UTF-8) rewrites on its own exactly as it does in `shown`, the
    /// rewritten `tail`, with every line still in place: a citation marker written across lines
    /// (`[1,` … `2]`) both moves lines and rewrites differently when cut, so it never gets settled.
    private static func canSettle(_ tail: String, shown: String, upTo offset: Int, sourceCount: Int) -> Bool {
        let newline = UInt8(ascii: "\n")
        guard tail.utf8.lazy.filter({ $0 == newline }).count == shown.utf8.lazy.filter({ $0 == newline }).count else {
            return false
        }
        let segment = String(tail[..<tail.utf8.index(tail.startIndex, offsetBy: offset)])
        return shown.utf8.starts(with: AnswerMarkdown.shown(segment, sourceCount: sourceCount, streaming: true).utf8)
    }
}
