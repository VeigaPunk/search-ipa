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
    /// arrived, then every valid `[n]` marker becomes a citation.
    public static func answer(_ answer: String, sourceCount: Int, streaming: Bool) -> [MarkdownBlock] {
        let shown = Citations.displayable(answer, sourceCount: sourceCount, streaming: streaming)
        return parse(Citations.linkify(shown, sourceCount: sourceCount), sourceCount: sourceCount)
    }
}
