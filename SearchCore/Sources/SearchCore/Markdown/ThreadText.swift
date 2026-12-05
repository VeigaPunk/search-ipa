import Foundation

/// Text the thread page shows around answers (Android ProviderNotes.kt and ThreadLinks.kt).
public enum ThreadNotes {
    private static let notSaved = " · not saved"

    /// The visible footer beside a finished answer's actions: its provider when known, then its
    /// mode, then "not saved" when the answer is shown but not kept.
    public static func answeredLabel(mode: SearchMode, provider: Provider?, saved: Bool) -> String {
        (provider.map { "\($0.label) · \(mode.label)" } ?? mode.label) + (saved ? "" : notSaved)
    }

    /// What the footer reads out to VoiceOver.
    public static func answeredDescription(mode: SearchMode, provider: Provider?, saved: Bool) -> String {
        (provider.map { "Answered by \($0.label) · \(mode.label) mode" } ?? "Answered with \(mode.label) mode")
            + (saved ? "" : notSaved)
    }

    /// The line above the follow-up bar when the next question goes to `active` but the thread's
    /// last answer came from another provider, or from one that was not recorded. Nil when the
    /// thread has no answer yet, or the last one is `active`'s.
    public static func followUpNotice(_ thread: SearchThread, active: Provider?) -> String? {
        guard let active else { return nil }
        guard let lastAnswered = thread.turns.last(where: { $0.status != .streaming && !isBlank($0.answer) }) else { return nil }
        if lastAnswered.provider == active { return nil }
        return "Your next question goes to \(active.label). Earlier answers are not sent to it."
    }

    static func isBlank(_ text: String) -> Bool { text.allSatisfy { $0.isWhitespace } }
}

/// Discover story text (Android DiscoverViewModel.kt).
public enum DiscoverText {
    // Constant patterns: a failure is a programming error the tests catch.
    private static let siteSuffix = try! NSRegularExpression(pattern: "\\s+[|•·]\\s+[^|•·]{1,40}$")
    private static let whitespace = try! NSRegularExpression(pattern: "\\s+")

    /// The question a story tap asks: "Tell me about: <title>", with a trailing " | Site name" and
    /// final full stop dropped. Falls back to the domain for an untitled story.
    public static func storyQuestion(_ item: DiscoverItem) -> String {
        var title = replace(whitespace, in: item.title, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        title = replace(siteSuffix, in: title, with: "")
        while let last = title.last, last == "." || last == " " { title.removeLast() }
        if ThreadNotes.isBlank(title) { title = item.domain }
        return "Tell me about: \(title)"
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
