import Foundation

/// Calendar-day bucket of a thread in the Library.
public enum RecencyGroup: Int, CaseIterable, Sendable, Comparable {
    case today, yesterday, previous7Days, older

    public var label: String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .previous7Days: return "Previous 7 days"
        case .older: return "Older"
        }
    }

    public static func < (lhs: RecencyGroup, rhs: RecencyGroup) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Bucket of `epochMillis` relative to `nowMillis`, by calendar day in `calendar`'s time zone.
    public init(epochMillis: Int64, nowMillis: Int64, calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(epochMillis) / 1000))
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(nowMillis) / 1000))
        let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
        switch days {
        case ...0: self = .today
        case 1: self = .yesterday
        case 2...7: self = .previous7Days
        default: self = .older
        }
    }
}

/// The Library's pure row logic: search over titles and questions, "Not saved" marking, previews.
public enum LibraryFilter {
    /// How `thread` matches the search field.
    public enum Match: Equatable, Sendable {
        /// The title or a question has it, or the field is blank: the row shows its usual preview.
        case row
        /// Only an answer has it: the row shows the text around it.
        case answer(excerpt: String)
    }

    /// Looks for `query` (trimmed, case-insensitive) in the thread's title, its questions and then
    /// its answers, newest first; nil when nothing has it.
    public static func match(_ thread: SearchThread, query: String) -> Match? {
        let needle = query.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        if needle.isEmpty || inTitleOrQuestions(thread, needle) { return .row }
        return excerpt(thread, needle: needle).map { .answer(excerpt: $0) }
    }

    private static func inTitleOrQuestions(_ thread: SearchThread, _ needle: String) -> Bool {
        if title(thread).lowercased().contains(needle) { return true }
        // Kotlin matches the newline-joined search text, so a needle never spans two questions.
        return thread.turns.contains { $0.query.lowercased().contains(needle) }
    }

    private static let excerptLead = 16
    private static let excerptTail = 200

    /// The text around `needle` in the newest answer that has it, starting a little before it at a word.
    private static func excerpt(_ thread: SearchThread, needle: String) -> String? {
        let firstWord = needle.prefix { $0 != " " }
        for turn in thread.turns.reversed() {
            // Markdown is only taken out of answers that can match.
            guard turn.answer.range(of: firstWord, options: .caseInsensitive) != nil else { continue }
            let text = plainText(turn.answer, keepCode: true)
            guard let found = text.range(of: needle, options: .caseInsensitive) else { continue }
            var from = text.startIndex
            if let lead = text.index(found.lowerBound, offsetBy: -excerptLead, limitedBy: text.startIndex), lead > text.startIndex {
                from = text[lead..<found.lowerBound].firstIndex(of: " ").map { text.index(after: $0) } ?? found.lowerBound
            }
            let to = text.index(found.upperBound, offsetBy: excerptTail, limitedBy: text.endIndex) ?? text.endIndex
            return (from > text.startIndex ? "…" : "") + trimEnd(String(text[from..<to])) + (to < text.endIndex ? "…" : "")
        }
        return nil
    }

    /// Whether any of the thread's turns is kept; a thread with none lives only until the app
    /// closes and is marked "Not saved".
    public static func isSaved(_ thread: SearchThread, settings: AppSettings) -> Bool {
        thread.turns.contains { settings.savesHistory($0.provider) }
    }

    /// The row title: the thread's title, else its first question.
    public static func title(_ thread: SearchThread) -> String {
        let title = thread.title.allSatisfy(\.isWhitespace) ? (thread.turns.first?.query ?? "") : thread.title
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the thread's last turn is still being answered.
    public static func isStreaming(_ thread: SearchThread) -> Bool { thread.turns.last?.status == .streaming }

    /// Distinct source URLs across the thread's turns.
    public static func sourceCount(_ thread: SearchThread) -> Int {
        Set(thread.turns.flatMap { $0.sources.map(\.url) }).count
    }

    /// One line of plain text for the row: the latest answer, or a status while it streams or after it failed.
    public static func preview(_ thread: SearchThread) -> String {
        guard let last = thread.turns.last else { return "" }
        let lastAnswered = thread.turns.last { !isBlank($0.answer) }.map { answerPreview($0.answer) }
        if !isBlank(last.answer) { return answerPreview(last.answer) }
        if last.status == .streaming { return last.statusMessage ?? lastAnswered ?? "Searching…" }
        return lastAnswered ?? last.error ?? "The answer couldn't be finished."
    }

    /// Plain one-line preview of a Markdown answer: code blocks, images, citation markers (`[1]`,
    /// `[1, 2]`, `[^3]`, `[1](url)`, `【1】`), headings, quotes, list markers, tables and emphasis are
    /// removed; link text is kept; whitespace collapses. Capped at `maxLength` characters.
    public static func answerPreview(_ markdown: String, maxLength: Int = 280) -> String {
        let text = plainText(markdown)
        guard text.count > maxLength else { return text }
        return trimEnd(String(text.prefix(maxLength))) + "…"
    }

    private static func plainText(_ markdown: String, keepCode: Bool = false) -> String {
        var text = markdown
        text = ThreadExport.replacing(keepCode ? fenceLine : fencedCode, in: text) { _ in " " }
        text = ThreadExport.replacing(image, in: text) { _ in "" }
        text = ThreadExport.replacing(linkedCitation, in: text) { _ in "" }
        text = ThreadExport.replacing(link, in: text) { $0[1] }
        text = ThreadExport.replacing(citation, in: text) { _ in "" }
        text = ThreadExport.replacing(bracketCitation, in: text) { _ in "" }
        text = ThreadExport.replacing(html, in: text) { _ in "" }
        text = ThreadExport.replacing(horizontalRule, in: text) { _ in " " }
        text = ThreadExport.replacing(tableRule, in: text) { _ in " " }
        text = ThreadExport.replacing(headingLine, in: text) { g in trimEnd(g[1]) + ". " }
        text = ThreadExport.replacing(linePrefix, in: text) { _ in "" }
        text = text.replacingOccurrences(of: "|", with: " ").replacingOccurrences(of: "`", with: "")
        text = ThreadExport.replacing(strongOrStrike, in: text) { $0[2] }
        text = ThreadExport.replacing(emphasis, in: text) { $0[1] }
        return ThreadExport.trim(ThreadExport.replacing(whitespace, in: text) { _ in " " })
    }

    private static func isBlank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }
    private static func trimEnd(_ s: String) -> String {
        var t = Substring(s)
        while let last = t.last, last.isWhitespace { t.removeLast() }
        return String(t)
    }

    private static func regex(_ pattern: String, multiline: Bool = false) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: multiline ? [.anchorsMatchLines] : [])
    }

    private static let fencedCode = regex(#"```[\s\S]*?(?:```|$)"#)
    private static let fenceLine = regex(#"^\s*(?:```|~~~).*$"#, multiline: true)
    private static let image = regex(#"!\[[^\]]*]\([^)]*\)"#)
    private static let linkedCitation = regex(#"\s*\[\^?\d+]\([^)]*\)"#)
    private static let link = regex(#"\[([^\]]+)]\([^)]*\)"#)
    private static let citation = regex(#"\s*\[\^?\d+(?:\s*[,–-]\s*\^?\d+)*]"#)
    private static let bracketCitation = regex(#"\s*【[^】]*】"#)
    private static let html = regex(#"<[^>]+>"#)
    private static let horizontalRule = regex(#"^\s*(?:[-*_]\s*){3,}$"#, multiline: true)
    private static let tableRule = regex(#"^\s*\|?\s*:?-{3,}:?\s*(?:\|\s*:?-{3,}:?\s*)*\|?\s*$"#, multiline: true)
    private static let linePrefix = regex(#"^\s*(?:#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)+"#, multiline: true)
    private static let headingLine = regex(#"^\s{0,3}#{1,6}\s+([^\r\n]+)"#, multiline: true)
    private static let strongOrStrike = regex(#"(\*\*|__|~~)(.+?)\1"#)
    private static let emphasis = regex(#"(?<![\w*])[*_](?=\S)(.+?)(?<=\S)[*_](?![\w*])"#)
    private static let whitespace = regex(#"\s+"#)
}
