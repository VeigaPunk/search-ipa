import Foundation

/// Checks that an answer arrives in a language the ask accepts (`AskRequest.language`) and asks
/// `backend` once more when it clearly does not.
///
/// Answer text is held back until its first `windowLetters` letters of prose have arrived (or the
/// answer has ended), so nothing of a discarded answer is ever shown; after that verdict everything
/// streams straight through. Progress lines and sources are never held. The second attempt is not
/// checked again. Follow-up questions in a language outside the accepted ones are dropped on either
/// attempt.
///
/// Nothing is checked when the question names a language, and text the app wrote itself
/// (`AnswerEvent.appText`) ends the check: asking again would return the same text.
public final class LanguageGuardBackend: SearchBackend, Sendable {
    /// Letters of prose (code, URLs and markup excluded) that must arrive before the language is judged.
    static let windowLetters = 120
    /// An answer that opens with this much code or markup is judged on the prose it has.
    static let maxHeldCharacters = 4_000

    private let backend: SearchBackend
    private let reader: LanguageReader

    public init(backend: SearchBackend, reader: LanguageReader) {
        self.backend = backend
        self.reader = reader
    }

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] { try await backend.discover(topic) }

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        if request.language.namesLanguage { return backend.ask(request) }
        return answerStream { [backend, reader] emit in
            guard let found = try await Self.firstAttempt(request, backend: backend, reader: reader, emit: emit) else { return }
            try Task.checkCancellation()
            // Sources replace by contract: the discarded answer's list must not outlive it.
            emit(.sources([]))
            emit(.status(Self.restartMessage(found: found, wanted: request.language.code)))
            var retry = request
            retry.languageRetry = true
            // The provider's own progress lines would hide why the answer started over.
            let again = "Asking again in \(Languages.englishName(request.language.code))"
            for try await event in backend.ask(retry) {
                if case let .status(message) = event {
                    emit(.status("\(again) · \(message)"))
                } else {
                    Self.pass(event, accepted: request.language.accepted, reader: reader, emit: emit)
                }
            }
        }
    }

    /// Streams the first attempt. Returns the language of an answer that was discarded (its stream
    /// is cancelled by leaving the loop), or nil when the answer went through.
    private static func firstAttempt(_ request: AskRequest, backend: SearchBackend, reader: LanguageReader,
                                     emit: (AnswerEvent) -> Void) async throws -> String? {
        let accepted = request.language.accepted
        var held = ""
        var heldCharacters = 0
        var heldRelated: AnswerEvent?
        var letters = 0
        var judgeAt = windowLetters
        var open = false

        func release() {
            open = true
            if !held.isEmpty { emit(.textDelta(held)) }
            if let heldRelated { pass(heldRelated, accepted: accepted, reader: reader, emit: emit) }
        }

        do {
            for try await event in backend.ask(request) {
                if open {
                    pass(event, accepted: accepted, reader: reader, emit: emit)
                    continue
                }
                switch event {
                case .appText:
                    release()
                    emit(event)
                case let .textDelta(text):
                    held += text
                    heldCharacters += text.count
                    letters += Languages.letterCount(text)
                    let full = heldCharacters >= maxHeldCharacters
                    guard letters >= judgeAt || full else { continue }
                    let prose = Languages.prose(held)
                    let proseLetters = Languages.letterCount(prose)
                    if proseLetters >= windowLetters || full {
                        if let wrong = reader.outside(prose, accepted: accepted) { return wrong }
                        release()
                    } else {
                        // Code, links and markup so far: look again once the missing prose can have arrived.
                        judgeAt = letters + windowLetters - proseLetters
                    }
                case .related:
                    // Held with the text: follow-up questions of a discarded answer must not stay on the turn.
                    heldRelated = event
                case .status, .sources:
                    emit(event)
                }
            }
        } catch {
            // A failed answer keeps the text that had arrived, as it does without the check.
            if !open, !held.isEmpty, !(error is CancellationError) { emit(.textDelta(held)) }
            throw error
        }
        if open { return nil }
        // The answer ended inside the window: judge what there is.
        if let wrong = reader.outside(Languages.prose(held), accepted: accepted) { return wrong }
        release()
        return nil
    }

    private static func pass(_ event: AnswerEvent, accepted: Set<String>, reader: LanguageReader, emit: (AnswerEvent) -> Void) {
        if case let .related(questions) = event,
           reader.outside(Languages.prose(questions.joined(separator: " ")), accepted: accepted) != nil { return }
        emit(event)
    }

    /// Shown while the second attempt runs; some providers take minutes, so it says the work starts over.
    static func restartMessage(found: String, wanted: String) -> String {
        "The answer came back in \(Languages.englishName(found)), not \(Languages.englishName(wanted)). Asking again from the start"
    }
}
