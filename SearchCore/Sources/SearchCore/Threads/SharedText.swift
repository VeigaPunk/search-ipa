import Foundation

/// Text another app hands over for the ask field.
public enum SharedText {
    /// Longest text taken: Brave and Parallel get no more of a question.
    private static let maxCharacters = 4_000

    /// `text` as a question, or nil when there is none.
    public static func question(_ text: String) -> String? {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxCharacters)
        return question.isEmpty ? nil : String(question)
    }

    /// The ask field with `question` added below a draft that is already there.
    public static func adding(_ question: String, to draft: String) -> String {
        var kept = Substring(draft)
        while kept.last?.isWhitespace == true { kept.removeLast() }
        return kept.isEmpty || kept == question ? question : "\(kept)\n\n\(question)"
    }
}
