import Foundation

/// What one `agent_run` call reported.
enum McpAgentOutcome: Equatable, Sendable {
    case running(runId: String)
    case completed(McpAgentAnswer)

    /// Reads the agent_run result package: `{success, id, status, outputReady, output: {text,
    /// structured, grounding}, usage, costDollars}` as `structuredContent` (or, for clients that
    /// only read text, the same object serialized in the text block).
    static func parse(_ result: McpToolResult) throws -> McpAgentOutcome {
        guard let run = result.structured ?? JSON.parse(result.text), run.object != nil else { throw McpErrors.unreadable() }
        switch run["status"]?.string {
        case "running":
            guard let id = run["id"]?.string else { throw McpErrors.unreadable() }
            return .running(runId: id)
        case "completed":
            return .completed(try completed(run["output"]))
        case "failed":
            throw McpErrors.agentFailed(run["error"])
        case "cancelled":
            throw SearchError(.cancelled, "The Exa Agent run was cancelled before it finished.")
        default:
            throw McpErrors.unreadable()
        }
    }

    /// The answer comes from our `outputSchema` (`answer`, `sources`, `relatedQuestions`), so its [n]
    /// citations match `sources`. A run that returned no structured answer falls back to
    /// `output.text` with the run's grounding citations as sources and no related questions.
    private static func completed(_ output: JSON?) throws -> McpAgentAnswer {
        let structured = output?["structured"].flatMap { $0.object != nil ? $0 : nil }
        let structuredAnswer = structured?["answer"]?.string.flatMap { nonBlank($0) }
        guard let answer = (structuredAnswer ?? output?["text"]?.string.flatMap { nonBlank($0) })?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw SearchError(.server, "Exa Agent finished without writing an answer. Try again.")
        }
        let grounded = (output?["grounding"]?.array ?? []).flatMap { citations($0["citations"]?.array) }
        let groundedSources = McpSearchResults.distinct(grounded) { McpSearchResults.normalizeUrl($0.url) }
        guard structuredAnswer != nil else {
            return McpAgentAnswer(answer: answer, sources: groundedSources, related: [])
        }
        let related = Array(McpSearchResults.distinct(
            (structured?["relatedQuestions"]?.array ?? []).compactMap { $0.string.flatMap { nonBlank($0) } }
        ) { $0 }.prefix(5))

        // [n] is resolved by position, so duplicates and unusable entries are folded out of the list
        // and the answer's markers are renumbered to match what is left.
        var cited: [Source] = []
        var byUrl: [String: Int] = [:]
        let positions: [Int?] = (structured?["sources"]?.array ?? []).map { element in
            guard let source = citations([element]).first else { return nil }
            let key = McpSearchResults.normalizeUrl(source.url)
            if let existing = byUrl[key] { return existing }
            cited.append(source)
            byUrl[key] = cited.count
            return cited.count
        }
        if cited.isEmpty { return McpAgentAnswer(answer: answer, sources: groundedSources, related: related) }
        // A number past the end of `sources` never had a source: it stays as plain text.
        let renumbered = McpCitations.renumber(answer) { n in n > positions.count ? n : positions[n - 1] }
        return McpAgentAnswer(answer: renumbered, sources: cited, related: related)
    }

    private static func citations(_ array: [JSON]?) -> [Source] {
        (array ?? []).compactMap { citation in
            guard citation.object != nil,
                  let url = citation["url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  McpSearchResults.isWebUrl(url) else { return nil }
            var source = Source(url: url, title: citation["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            if source.title.isEmpty { source.title = source.domain }
            return source
        }
    }

    private static func nonBlank(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct McpAgentAnswer: Equatable, Sendable {
    let answer: String
    let sources: [Source]
    let related: [String]
}

/// Splits an answer at blank lines so it is emitted in the blocks it was written in; the parts join
/// back to `answer`.
func mcpAnswerBlocks(_ answer: String) -> [String] {
    let ns = answer as NSString
    var blocks: [String] = []
    var start = 0
    for gap in McpRegex(#"\n[ \t]*\n"#).ranges(answer) {
        let end = gap.location + gap.length
        blocks.append(ns.substring(with: NSRange(location: start, length: end - start)))
        start = end
    }
    if start < ns.length { blocks.append(ns.substring(from: start)) }
    return blocks
}

/// The status line while Exa Agent works: the opening line for a few seconds, then "Researching…",
/// then "Still working — 25 s", with the number of sources the Agent reports in its progress
/// notifications once it reports any.
final class McpResearchProgress: @unchecked Sendable {
    private static let openingSeconds = 8
    private static let researchingSeconds = 20
    private static let sourceCount = McpRegex(#"\b(\d+) sources?\b"#)

    private let opening: String
    private let elapsed: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var sourcesFound = 0
    private var shown: String

    /// `elapsed` is the time since the research started.
    init(opening: String, elapsed: @escaping @Sendable () -> TimeInterval) {
        self.opening = opening
        self.elapsed = elapsed
        shown = opening
    }

    /// The current line when it differs from the last one returned; nil when nothing changed.
    func next() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return nextLocked()
    }

    /// Takes a progress notification message; returns a new line when it reports more sources.
    func update(_ message: String) -> String? {
        guard let count = McpResearchProgress.sourceCount.firstMatch(message)?[1].flatMap({ Int($0) }) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if count <= sourcesFound { return nil }
        sourcesFound = count
        return nextLocked()
    }

    private func nextLocked() -> String? {
        let line = self.line()
        if line == shown { return nil }
        shown = line
        return line
    }

    private func line() -> String {
        let seconds = Int(elapsed())
        let found = sourcesFound
        if seconds < McpResearchProgress.openingSeconds {
            return found > 0 ? "Reading \(McpResearchProgress.sources(found))" : opening
        }
        if seconds < McpResearchProgress.researchingSeconds {
            return found > 0 ? "Researching · \(McpResearchProgress.sources(found)) found" : "Researching…"
        }
        return "Still working — \(McpResearchProgress.elapsedText(seconds))" + (found > 0 ? " · \(McpResearchProgress.sources(found))" : "")
    }

    static func sources(_ count: Int) -> String { count == 1 ? "1 source" : "\(count) sources" }

    private static func elapsedText(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(String(format: "%02d", seconds % 60)) s"
    }
}
