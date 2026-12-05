import Foundation

/// What one piece of Brave's answer stream means to the app.
enum BraveStreamPiece: Equatable {
    case text(String)
    case citation(url: String, favicon: String?, snippet: String?)
    case progress(String)
    case blindspots(String)
}

/// Incremental parser for the `delta.content` strings of Brave's Answers stream. Tags may arrive
/// whole in one delta, split across several deltas, or glued to ordinary text; text is released as
/// soon as it cannot be the start of a tag. Works on Unicode scalars so a combining mark after a tag
/// cannot hide it.
struct BraveAnswerStreamParser {
    private struct Tag {
        let name: String
        let open: [Unicode.Scalar]
        let close: [Unicode.Scalar]

        init(_ name: String) {
            self.name = name
            open = Array("<\(name)>".unicodeScalars)
            close = Array("</\(name)>".unicodeScalars)
        }
    }

    private static let tags = ["citation", "usage", "queries", "analyzing", "thinking", "progress", "blindspots"].map(Tag.init)
    /// `<answer>` markers carry no meaning for the app: the text between them streams like any other text.
    private static let markers = ["<answer>", "</answer>"].map { Array($0.unicodeScalars) }
    private static let tokens = tags.flatMap { [$0.open, $0.close] } + markers
    private static let maxSnippet = 300
    private static let maxQuery = 80

    private var buffer: [Unicode.Scalar] = []
    private var capturing: Tag?

    init() {}

    mutating func feed(_ content: String) -> [BraveStreamPiece] {
        buffer.append(contentsOf: content.unicodeScalars)
        var pieces: [BraveStreamPiece] = []
        while true {
            if let tag = capturing {
                guard let end = Self.index(of: tag.close, in: buffer) else { break }
                let body = Self.string(buffer[..<end])
                buffer.removeFirst(end + tag.close.count)
                capturing = nil
                if let piece = Self.piece(for: tag.name, body: body) { pieces.append(piece) }
                continue
            }
            guard let opening = buffer.firstIndex(of: "<") else {
                Self.addText(&pieces, Self.string(buffer[...]))
                buffer.removeAll()
                break
            }
            if opening > 0 {
                Self.addText(&pieces, Self.string(buffer[..<opening]))
                buffer.removeFirst(opening)
            }
            if let start = Self.tags.first(where: { buffer.starts(with: $0.open) }) {
                buffer.removeFirst(start.open.count)
                capturing = start
                continue
            }
            if let marker = Self.markers.first(where: { buffer.starts(with: $0) }) {
                buffer.removeFirst(marker.count)
                continue
            }
            // A lone "<" (or the head of a tag) may still grow into a tag, so hold it until more text arrives.
            if Self.tokens.contains(where: { buffer.count < $0.count && $0.starts(with: buffer) }) { break }
            Self.addText(&pieces, "<")
            buffer.removeFirst()
        }
        return pieces
    }

    /// End of stream: releases held text; drops an unterminated captured tag.
    mutating func finish() -> [BraveStreamPiece] {
        var pieces: [BraveStreamPiece] = []
        if capturing == nil { Self.addText(&pieces, Self.string(buffer[...])) }
        buffer.removeAll()
        capturing = nil
        return pieces
    }

    private static func piece(for tag: String, body: String) -> BraveStreamPiece? {
        switch tag {
        case "citation": return citation(body)
        case "queries": return queriesPiece(body)
        case "analyzing": return .progress("Reading sources")
        case "thinking": return .progress("Choosing the best sources")
        case "progress": return .progress("Researching")
        case "blindspots":
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .blindspots(text)
        default: return nil // usage
        }
    }

    private static func citation(_ body: String) -> BraveStreamPiece? {
        guard let citation = JSON.parse(body), citation.object != nil,
              let url = stringValue(citation["url"]) else { return nil }
        return .citation(url: url, favicon: stringValue(citation["favicon"]), snippet: stringValue(citation["snippet"]).flatMap(plainSnippet))
    }

    private static func queriesPiece(_ body: String) -> BraveStreamPiece {
        let queries = queriesOf(body)
        switch queries.count {
        case 0: return .progress("Searching the web")
        case 1: return .progress("Searching for “\(BraveText.prefixUTF16(queries[0], maxQuery))”")
        default: return .progress("Searching for “\(BraveText.prefixUTF16(queries[0], maxQuery))” and \(queries.count - 1) more")
        }
    }

    private static func queriesOf(_ body: String) -> [String] {
        let values: [String]
        switch JSON.parse(body) {
        case let .array(items)?:
            values = items.compactMap(\.string)
        case let .object(fields)?:
            // JSON objects here are unordered: prefer a `queries` array, else the first array by key.
            let array = fields["queries"]?.array ?? fields.keys.sorted().lazy.compactMap { fields[$0]?.array }.first
            values = (array ?? []).compactMap(\.string)
        default:
            values = body.components(separatedBy: .newlines)
        }
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func stringValue(_ value: JSON?) -> String? {
        guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func plainSnippet(_ snippet: String) -> String? {
        let text = BraveText.prefixUTF16(BraveText.collapseWhitespace(BraveText.replace(BraveText.htmlTag, in: snippet, with: "")), maxSnippet)
        return text.isEmpty ? nil : text
    }

    /// Appends `text`, merging with a text piece produced earlier by the same feed/finish call.
    private static func addText(_ pieces: inout [BraveStreamPiece], _ text: String) {
        guard !text.isEmpty else { return }
        if case let .text(last)? = pieces.last {
            pieces[pieces.count - 1] = .text(last + text)
        } else {
            pieces.append(.text(text))
        }
    }

    private static func index(of token: [Unicode.Scalar], in buffer: [Unicode.Scalar]) -> Int? {
        guard buffer.count >= token.count else { return nil }
        for start in 0...(buffer.count - token.count) where buffer[start] == token[0] {
            if buffer[start..<(start + token.count)].elementsEqual(token) { return start }
        }
        return nil
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        String(String.UnicodeScalarView(scalars))
    }
}
