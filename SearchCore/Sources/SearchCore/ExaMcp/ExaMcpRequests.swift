import Foundation

enum McpToolNames {
    static let webSearch = "web_search_exa"
    static let advancedSearch = "web_search_advanced_exa"
    static let agentRun = "agent_run"
}

/// Tool arguments for the answer pipeline and the Discover feed.
enum McpRequests {
    private static let historyTurns = 3
    private static let historyAnswerChars = 500
    private static let maxObjective = 4_000
    private static let whitespace = McpRegex(#"\s+"#)

    // MARK: web_search_exa

    /// Early sources for `request`. The pages come back in the language of the words in `query`, so a
    /// follow-up sends its latest question alone and leaves the earlier questions to the objective,
    /// which is enough for pronouns ("how old is he?") to find the right pages. A server whose schema
    /// takes no objective gets the previous question in the query instead.
    static func webSearch(_ request: AskRequest, search: McpTool?) -> JSON {
        let question = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var args: [String: JSON] = [:]
        let withObjective = search?.accepts("objective") == true
        if !withObjective, let previous = earlierQuestions(request.history).last {
            args["query"] = .string("\(previous.prefix(200)) \(question)")
        } else {
            args["query"] = .string(question)
        }
        args["numResults"] = .number(Double(numResults(request.mode)))
        if withObjective { args["objective"] = .string(objective(request)) }
        return .object(args)
    }

    static func numResults(_ mode: SearchMode) -> Int {
        switch mode {
        case .fast: return 6
        case .search: return 8
        case .pro: return 10
        case .research: return 12
        }
    }

    /// The conversation, the `Focus` source preference and the page language. Only the question has
    /// no length bound, so it is the part that gives way to `maxObjective`.
    private static func objective(_ request: AskRequest) -> String {
        var rest = ""
        let earlier = earlierQuestions(request.history)
        if !earlier.isEmpty {
            rest += ". It is a follow-up in a conversation that earlier asked: "
            rest += earlier.map { "\"\($0.prefix(200))\"" }.joined(separator: "; ")
        }
        rest += ". Rank specific, authoritative pages first; skip thin, off-topic or duplicate pages."
        if let preference = sourcePreference(request.focus) { rest += " " + preference }
        // English questions already get English pages only, so their objective says nothing about language.
        if request.language.code != "en" { rest += " Prefer pages written in \(LanguageDirective.language(request))." }
        let opening = "Find pages that directly answer: \""
        let question = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return opening + question.prefix(max(0, maxObjective - opening.count - 1 - rest.count)) + "\"" + rest
    }

    private static func earlierQuestions(_ history: [Turn]) -> [String] {
        Array(history.map { $0.query.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.suffix(historyTurns))
    }

    // MARK: agent_run

    /// A new Agent run that writes the answer, its sources and three follow-up questions. For a
    /// server without `systemPrompt` the query is the whole prompt: the language rules open it (after
    /// the lead on a second attempt) and the reminder of `agentQuery` closes it.
    static func agentRun(_ request: AskRequest, agent: McpTool) -> JSON {
        var args: [String: JSON] = [:]
        if agent.accepts("systemPrompt") {
            args["query"] = .string(agentQuery(request))
            args["systemPrompt"] = .string(systemPrompt(request))
        } else {
            let rules = LanguageDirective.answer(request) + " " + LanguageDirective.related(request)
            args["query"] = .string([LanguageDirective.lead(request), rules, agentQuery(request)].compactMap { $0 }.joined(separator: "\n\n"))
        }
        if agent.accepts("outputSchema") { args["outputSchema"] = answerSchema(request) }
        if let effort = effort(request.mode, allowed: agent.allowedValues("effort")) { args["effort"] = .string(effort) }
        return .object(args)
    }

    /// Continues waiting on a run that reported `status: "running"`.
    static func agentResume(_ runId: String) -> JSON { ["runId": .string(runId)] }

    /// Fixed-price efforts keep each mode's cost and latency predictable: FAST and SEARCH use the two
    /// quickest efforts, PRO the API's recommended default, RESEARCH the most thorough fixed effort.
    /// The metered `auto` / `ultra` efforts are never used. Falls back along the list when the
    /// server's enum lacks a value; nil (server default) when it has none of them.
    static func effort(_ mode: SearchMode, allowed: [String]?) -> String? {
        let preference: [String]
        switch mode {
        case .fast: preference = ["minimal", "low"]
        case .search: preference = ["low"]
        case .pro: preference = ["medium"]
        case .research: preference = ["xhigh", "high"]
        }
        guard let allowed else { return preference.first }
        return preference.first { allowed.contains($0) }
    }

    /// The task for the Agent: the replayed conversation, then the question. The answer language closes
    /// it, so earlier answers in another language are not the last thing the Agent reads.
    static func agentQuery(_ request: AskRequest) -> String {
        let earlier = request.history(for: .exa)
            .filter { !$0.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(historyTurns)
        var out = ""
        if !earlier.isEmpty {
            out += "Conversation so far (oldest first):\n"
            for turn in earlier {
                out += "User: \(turn.query.trimmingCharacters(in: .whitespacesAndNewlines))\n"
                if let answer = compactAnswer(turn) { out += "Assistant: \(answer)\n" }
            }
            out += "\nFollow-up question: "
        }
        out += request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return out + "\n\n" + LanguageDirective.reminder(request)
    }

    private static func compactAnswer(_ turn: Turn) -> String? {
        let stripped = HistoryCitations.strip(turn.answer, sourceCount: turn.sources.count)
        let text = whitespace.replace(in: stripped, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if text.count <= historyAnswerChars { return text }
        let head = String(text.prefix(historyAnswerChars))
        guard let space = head.lastIndex(of: " ") else { return head + "…" }
        return String(head[..<space]) + "…"
    }

    static func systemPrompt(_ request: AskRequest) -> String {
        var out = LanguageDirective.lead(request).map { $0 + " " } ?? ""
        out += "You are the answer engine of a search app. Answer the user's question directly in well-structured Markdown: " +
            "lead with the answer in one or two sentences, then add short sections, bullet lists or a table only where they help. " +
            "No preamble and do not restate the question. "
        out += "Cite sources inline with bracketed numbers such as [1] or [2][3], where the number is the 1-based position of the source " +
            "in the `sources` array you return; list every cited source there exactly once, in citation order. "
        out += "Put the whole Markdown answer in `answer`, and give three short follow-up questions the user is likely to ask next in `relatedQuestions`. "
        switch request.mode {
        case .fast: out += "Keep it brief: two to four sentences or a short list."
        case .search: out += "Keep it concise, around 150 to 300 words."
        case .pro: out += "Give a thorough answer with short sections, checking key facts across several sources."
        case .research: out += "Write an in-depth report with headings that compares sources and notes disagreements or open questions."
        }
        if let preference = sourcePreference(request.focus) { out += " " + preference }
        // Last, so they outweigh the English instructions above and the language of the sources.
        out += " " + LanguageDirective.answer(request) + " " + LanguageDirective.related(request)
        return out
    }

    private static func sourcePreference(_ focus: Focus) -> String? {
        switch focus {
        case .web: return nil
        case .academic: return "Prefer scholarly sources: peer-reviewed papers, preprints such as arXiv, and university or research-institute pages."
        case .news: return "Prefer recent reporting from established news outlets and give dates for time-sensitive facts."
        case .social: return "Prefer discussions and first-hand experiences on Reddit, X, Hacker News and forums."
        case .code: return "Prefer official documentation, GitHub repositories and issues, and Stack Overflow; put code in fenced blocks."
        }
    }

    /// Agent API `outputSchema`: the answer, its numbered sources and follow-up questions in one run.
    static func answerSchema(_ request: AskRequest) -> JSON {
        let language = LanguageDirective.language(request)
        return [
            "type": "object",
            "properties": [
                "answer": [
                    "type": "string",
                    "description": .string("The complete answer in Markdown with inline [n] citations, written in \(language) "
                        + "unless the user's latest question explicitly asks for another language."),
                ],
                "sources": [
                    "type": "array",
                    "maxItems": 20,
                    "description": "Every source cited in the answer, in citation order: [1] is the first entry.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "url": ["type": "string", "format": "uri"],
                            "title": ["type": "string"],
                        ],
                        "required": ["url", "title"],
                    ],
                ],
                "relatedQuestions": [
                    "type": "array",
                    "maxItems": 3,
                    "description": .string("Three short follow-up questions, written in \(language)."),
                    "items": ["type": "string"],
                ],
            ],
            "required": ["answer", "sources", "relatedQuestions"],
        ]
    }

    // MARK: Discover

    private static let discoverDays = 2
    private static let discoverResults = 30

    private static func discoverQuery(_ topic: DiscoverTopic) -> String {
        switch topic {
        case .top: return "Breaking news story about a major world event"
        case .tech: return "News article about a new development in technology or science"
        case .business: return "Financial news article about markets, companies or the economy"
        case .culture: return "News article about arts and culture: film, music, books, art or television"
        case .sports: return "Sports news report on a game result or a major sports story"
        }
    }

    /// News category plus a published-date floor: the freshest feed the advanced search offers.
    static func discoverAdvanced(_ topic: DiscoverTopic, today: Date) -> JSON {
        [
            "query": .string(discoverQuery(topic)),
            "category": "news",
            "startPublishedDate": .string(isoDay(daysBefore(today, discoverDays))),
            "numResults": .number(Double(discoverResults)),
            "enableHighlights": true,
            "highlightsMaxCharacters": 300,
            "type": "auto",
        ]
    }

    /// Fallback when the advanced search is not offered: a dated query on the plain search tool.
    static func discoverWebSearch(_ topic: DiscoverTopic, today: Date, search: McpTool?) -> JSON {
        let formatter = DateFormatter()
        formatter.calendar = utcCalendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utcCalendar.timeZone
        formatter.dateFormat = "MMMM d, yyyy"
        var args: [String: JSON] = [
            "query": .string("\(discoverQuery(topic)), published \(formatter.string(from: today))"),
            "numResults": .number(Double(discoverResults)),
        ]
        if search?.accepts("objective") == true {
            args["objective"] = .string(
                "Individual news articles published on or after \(isoDay(daysBefore(today, discoverDays))); " +
                    "no home pages, section pages or roundups."
            )
        }
        return .object(args)
    }

    /// Calendar days in UTC, like the Android app's `LocalDate.now(Clock.systemUTC())`.
    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static func daysBefore(_ date: Date, _ days: Int) -> Date {
        utcCalendar.date(byAdding: .day, value: -days, to: date) ?? date
    }

    private static func isoDay(_ date: Date) -> String {
        let parts = utcCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
