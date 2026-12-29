import Foundation

/// The language instructions every answer provider gets. They name the language the app resolved for
/// the ask: English prompt scaffolding and foreign-language sources otherwise pull an answer away
/// from the question.
enum LanguageDirective {
    /// The answer language as a provider is told it, e.g. "Portuguese (português, pt)".
    static func language(_ request: AskRequest) -> String { Languages.describe(request.language.code) }

    /// The rule for the answer. Goes last in a prompt, after the instructions and sources it has to outweigh.
    static func answer(_ request: AskRequest) -> String {
        let exception = request.language.fromQuestion
            ? "Use a different language only when the user's latest question explicitly asks for it."
            // The language is a guess from earlier questions or the device, so a clear sentence overrides it.
            : "Use a different language only when the user's latest question explicitly asks for it, "
                + "or is itself a full sentence clearly written in that other language."
        return "Language: write the entire answer in \(language(request)), "
            + "even when the sources, the earlier conversation or these instructions are in another language. "
            + exception
    }

    /// Opens the prompt of a second attempt, after an answer in another language was discarded; nil
    /// on a first attempt. `answer` still closes the prompt.
    static func lead(_ request: AskRequest) -> String? {
        guard request.languageRetry else { return nil }
        return "Important: write the entire answer in \(language(request)) unless the user's latest question explicitly asks for another language."
    }

    /// One line that restates the language directly after the question.
    static func reminder(_ request: AskRequest) -> String {
        "Answer language: \(language(request)), unless the question above explicitly asks for another."
    }

    /// For prompts that generate follow-up questions.
    static func related(_ request: AskRequest) -> String { "Write the follow-up questions in \(language(request))." }
}
