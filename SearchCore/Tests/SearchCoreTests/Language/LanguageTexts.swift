@testable import SearchCore

/// What a request in the default test language (English) tells a provider.
let englishRule = "Language: write the entire answer in English (en), "
    + "even when the sources, the earlier conversation or these instructions are in another language. "
    + "Use a different language only when the user's latest question explicitly asks for it."
let englishRelatedRule = "Write the follow-up questions in English (en)."
let englishReminder = "Answer language: English (en), unless the question above explicitly asks for another."

/// The answer language of a question clearly written in `code`.
func answerIn(_ code: String) -> AnswerLanguage {
    AnswerLanguage(code: code, fromQuestion: true, accepted: [code], namesLanguage: false)
}

/// The language is unclear; `code` is the guess.
func guessed(_ code: String, _ alsoAccepted: String...) -> AnswerLanguage {
    AnswerLanguage(code: code, fromQuestion: false, accepted: Set([code] + alsoAccepted), namesLanguage: false)
}
