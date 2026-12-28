import Foundation

/// One language a text may be written in: a BCP-47 code and the detector's confidence, 0 to 1.
public struct LanguageCandidate: Equatable, Sendable {
    public var code: String
    public var confidence: Double

    public init(_ code: String, _ confidence: Double) {
        self.code = code
        self.confidence = confidence
    }
}

/// Tells which language a text is written in, on the device and without the network.
public protocol LanguageDetector: Sendable {
    /// Languages `text` may be written in, most likely first; empty when the detector cannot tell.
    func detect(_ text: String) -> [LanguageCandidate]
}

#if canImport(NaturalLanguage)
import NaturalLanguage

/// Apple's on-device recognizer (Android uses ML Kit).
public struct SystemLanguageDetector: LanguageDetector {
    public init() {}

    public func detect(_ text: String) -> [LanguageCandidate] {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 5)
            .filter { $0.key != .undetermined }
            .map { LanguageCandidate($0.key.rawValue, $0.value) }
            .sorted { $0.confidence != $1.confidence ? $0.confidence > $1.confidence : $0.code < $1.code }
    }
}
#endif

/// Decides when a `LanguageDetector`'s answer is sure enough to act on.
///
/// The thresholds are the Android app's, chosen from ML Kit's scores; Apple's recognizer scores a
/// little differently, and a reading below them only means "cannot tell".
public struct LanguageReader: Sendable {
    /// What the app makes of a text.
    struct Reading: Equatable {
        /// Primary subtag of the language the text is clearly written in; nil when too short or ambiguous to say.
        var language: String?
        /// Primary subtags of the languages it may be written in, most likely first; also filled when `language` is nil.
        var plausible: [String]
    }

    private static let questionConfidence = 0.80
    private static let skeletonConfidence = 0.85
    private static let agreedConfidence = 0.65
    private static let answerMinLetters = 40
    private static let answerConfidence = 0.90

    private let detector: LanguageDetector

    public init(detector: LanguageDetector) { self.detector = detector }

    /// The language of a user's question, when it reads as a sentence (see `Languages.outline`). A
    /// bare name or a string of keywords never has one, however sure the detector sounds.
    ///
    /// A sentence is read twice when it holds names or borrowed terms: whole, and without them.
    /// Names pull the whole reading towards their own language ("Quem é Taylor Swift?"), so the
    /// reading without them decides when the two disagree.
    func question(_ text: String) -> Reading {
        let prose = Languages.prose(text)
        let outline = Languages.outline(prose)
        let whole = score(prose)
        guard outline.sentence else { return Reading(language: nil, plausible: whole.plausible) }
        if outline.skeleton == prose {
            return Reading(language: whole.confidence >= Self.questionConfidence ? whole.language : nil, plausible: whole.plausible)
        }
        let skeleton = score(outline.skeleton)
        var language: String?
        if skeleton.confidence >= Self.skeletonConfidence {
            language = skeleton.language
        } else if let a = whole.language, let b = skeleton.language, Languages.same(a, b),
                  (whole.confidence + skeleton.confidence) / 2 >= Self.agreedConfidence {
            language = a
        }
        return Reading(language: language, plausible: Languages.distinct(skeleton.plausible + whole.plausible))
    }

    /// The language `prose` (see `Languages.prose`) is clearly written in when that is none of
    /// `accepted`; nil when it is one of them, a relative of one, or cannot be told.
    func outside(_ prose: String, accepted: Set<String>) -> String? {
        guard Languages.letterCount(prose) >= Self.answerMinLetters else { return nil }
        let scores = score(prose)
        guard let found = scores.top, scores.relatives >= Self.answerConfidence,
              !accepted.contains(where: { Languages.same($0, found) }) else { return nil }
        return found
    }

    private func score(_ prose: String) -> Scores {
        guard prose.contains(where: \.isLetter) else { return Scores(candidates: [], romanised: false) }
        let detected = detector.detect(prose)
        let romanised = detected.first?.code.lowercased().hasSuffix("-latn") == true
        let candidates = detected.compactMap { candidate in
            Languages.primary(candidate.code).map { LanguageCandidate($0, candidate.confidence) }
        }
        return Scores(candidates: candidates, romanised: romanised)
    }

    /// A detector's candidates for one text, as primary subtags, most likely first.
    private struct Scores {
        let candidates: [LanguageCandidate]
        let romanised: Bool

        var top: String? { candidates.first?.code }

        /// Relatives share one vote: Danish 0.58 with Norwegian 0.41 is a sure "Danish or Norwegian".
        var relatives: Double {
            guard let top else { return 0 }
            return candidates.filter { Languages.same($0.code, top) }.reduce(0) { $0 + $1.confidence }
        }

        /// What a question may be named as: not a language read off Latin letters that has its own script.
        var language: String? { romanised ? nil : top }

        /// For a question, look-alikes vote with the top language too: Portuguese 0.74 with Galician 0.13 is Portuguese.
        var confidence: Double {
            guard let top else { return 0 }
            return candidates.filter { Languages.supports($0.code, top) }.reduce(0) { $0 + $1.confidence }
        }

        var plausible: [String] {
            Array(Languages.distinct(candidates.filter { $0.confidence >= 0.10 }.map(\.code)).prefix(3))
        }
    }
}

/// Works out, once per ask, which language the answer should be written in: the language of the
/// question when that is clear, otherwise the language of the most recent earlier question that is,
/// otherwise a device language.
public struct AnswerLanguageResolver: Sendable {
    private let reader: LanguageReader
    /// BCP-47 tags of the user's device languages, most preferred first.
    private let deviceLanguages: @Sendable () -> [String]

    public init(reader: LanguageReader, deviceLanguages: @escaping @Sendable () -> [String]) {
        self.reader = reader
        self.deviceLanguages = deviceLanguages
    }

    public func resolve(_ query: String, history: [Turn]) -> AnswerLanguage {
        let device = Languages.distinct(deviceLanguages().compactMap(Languages.primary))
        let question = reader.question(query)
        let namesLanguage = Languages.namesLanguage(query, in: question.plausible + device)

        if let detected = question.language {
            // A detector mixes up relatives (Norwegian and Danish, Croatian and Serbian): the user's own one is the better name.
            let code = device.first { Languages.same($0, detected) } ?? detected
            return AnswerLanguage(code: code, fromQuestion: true, accepted: [code], namesLanguage: namesLanguage)
        }
        var earlier: String?
        for turn in history.reversed() {
            earlier = reader.question(turn.query).language
            if earlier != nil { break }
        }
        // Of the device languages, one the question may be written in beats the first.
        let code = earlier ?? device.first { question.plausible.contains($0) } ?? device.first ?? "en"
        // The target is a guess here, so anything the user reads or may have written passes.
        return AnswerLanguage(code: code, fromQuestion: false,
                              accepted: Set([code] + device + question.plausible), namesLanguage: namesLanguage)
    }
}
