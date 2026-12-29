import Foundation

/// Language codes, names and the prose of a Markdown text, as the answer-language checks need them.
enum Languages {

    // MARK: Codes

    /// Old codes some platforms still hand out for languages that have a newer one.
    private static let replaced = ["iw": "he", "in": "id", "ji": "yi", "tl": "fil"]

    /// Languages a detector commonly mistakes for one another, or that a reader of one follows in
    /// the other: an answer in any member counts as an answer in every member.
    private static let families: [Set<String>] = [
        ["no", "nb", "nn", "da"], ["id", "ms"], ["hr", "sr", "bs"], ["zh", "yue", "cmn"],
    ]

    /// Smaller languages a detector offers beside a larger one for a short question written in the
    /// larger one. Used only to decide what a question is written in, where their scores count for
    /// the larger language; never the other way round.
    private static let lookAlikes: [String: Set<String>] = ["pt": ["gl"], "es": ["ca"], "ar": ["sd"]]

    /// Lowercase primary subtag of a BCP-47 tag ("pt-BR" gives "pt"); nil for "und" or anything that is not a language code.
    static func primary(_ tag: String) -> String? {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtag = trimmed.prefix { $0 != "-" && $0 != "_" }.lowercased()
        guard (2...3).contains(subtag.count), subtag != "und", subtag.allSatisfy({ $0 >= "a" && $0 <= "z" }) else { return nil }
        return replaced[subtag] ?? subtag
    }

    /// Whether two primary subtags name the same language or two languages of one family.
    static func same(_ a: String, _ b: String) -> Bool {
        a == b || families.contains { $0.contains(a) && $0.contains(b) }
    }

    /// Whether a score for `candidate` also speaks for `language`: the same language, a relative, or a look-alike of it.
    static func supports(_ candidate: String, _ language: String) -> Bool {
        same(candidate, language) || lookAlikes[language]?.contains(candidate) == true
    }

    static func distinct(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        return codes.filter { seen.insert($0).inserted }
    }

    static func letterCount(_ text: String) -> Int { text.reduce(0) { $1.isLetter ? $0 + 1 : $0 } }

    // MARK: Names

    /// English name of `code`, e.g. "Portuguese"; the code itself when the platform has no name for it.
    static func englishName(_ code: String) -> String { name(of: code, in: "en") ?? code }

    /// English name, the language's own name and the code, e.g. "Portuguese (português, pt)".
    static func describe(_ code: String) -> String {
        let english = englishName(code)
        if english == code { return code }
        guard let own = name(of: code, in: code), own != code, own.lowercased() != english.lowercased() else {
            return "\(english) (\(code))"
        }
        return "\(english) (\(own), \(code))"
    }

    private static func name(of code: String, in language: String) -> String? {
        let name = Locale(identifier: language).localizedString(forLanguageCode: code)
        return name.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
    }

    /// Shorter alphabetic names ("Ido", "Twi", "Ewe") are also everyday words in other languages.
    private static let minNameLetters = 4

    /// Lowercase language names per language they are written in.
    private final class NameCache: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String: [String]] = [:]

        func names(in language: String) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            if let known = names[language] { return known }
            let codes = NSLocale.isoLanguageCodes.filter { $0.count == 2 }
            let found = Languages.distinct(codes.compactMap { code -> String? in
                guard let name = Languages.name(of: code, in: language)?.lowercased(), name != code, let first = name.first,
                      name.count >= Languages.minNameLetters || Languages.isUnspaced(first) else { return nil }
                return name
            })
            names[language] = found
            return found
        }
    }

    private static let cache = NameCache()

    /// Whether `text` contains the name of a language, as English or one of `languages` (primary
    /// subtags) calls it. Names are matched as whole words, so an inflected form is not recognised.
    static func namesLanguage(_ text: String, in languages: [String]) -> Bool {
        let lowered = Array(text.lowercased())
        return distinct(["en"] + languages).contains { language in
            cache.names(in: language).contains { containsWord(lowered, Array($0)) }
        }
    }

    private static func containsWord(_ text: [Character], _ word: [Character]) -> Bool {
        guard let first = word.first, let last = word.last, text.count >= word.count else { return false }
        for start in 0...(text.count - word.count) where text[start] == first {
            let end = start + word.count
            guard text[start..<end].elementsEqual(word) else { continue }
            let opens = start == 0 || !text[start - 1].isLetter || isUnspaced(first)
            let closes = end == text.count || !text[end].isLetter || isUnspaced(last)
            if opens && closes { return true }
        }
        return false
    }

    // MARK: Scripts

    /// Scripts where a name sits directly against its neighbours: no spaces, or particles attached to it.
    static func isUnspaced(_ character: Character) -> Bool { isHan(character) || isUnspacedOwnScript(character) }

    private static func isHan(_ character: Character) -> Bool {
        guard let v = character.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x2E80...0x2FDF, 0x3005, 0x3007, 0x3021...0x3029, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }

    /// Kana, Hangul, Thai, Lao, Khmer and Myanmar: scripts one language uses.
    private static func isUnspacedOwnScript(_ character: Character) -> Bool {
        guard let v = character.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x3041...0x3096, 0x309D...0x309F, 0x30A1...0x30FA, 0x30FD...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF6F, 0xFF71...0xFF9D, // kana
             0x1100...0x11FF, 0x3131...0x318E, 0xA960...0xA97F, 0xAC00...0xD7FF, // Hangul
             0x0E01...0x0E3A, 0x0E40...0x0E5B, 0x0E80...0x0EFF, 0x1780...0x17FF, 0x1000...0x109F:
            return true
        default:
            return false
        }
    }

    private static func isLatin(_ character: Character) -> Bool {
        guard let v = character.unicodeScalars.first?.value else { return false }
        switch v {
        case 0x41...0x5A, 0x61...0x7A, 0xAA, 0xBA, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2AF, 0x1E00...0x1EFF, 0x2C60...0x2C7F,
             0xA722...0xA7FF, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return true
        default:
            return false
        }
    }

    // MARK: Questions

    /// A question with its names and foreign terms set aside.
    struct Outline {
        /// The words that carry the question's own language; the question itself when nothing was set aside.
        var skeleton: String
        /// False for a bare name or a string of keywords, whose language says little about the user's.
        var sentence: Bool
    }

    private static let sentenceMarks: Set<Character> = ["?", "¿", "!", "¡", "？", "！", "؟"]

    /// Without a question mark, this many words make a sentence; fewer are as often a name ("rio de janeiro").
    private static let sentenceWords = 4

    /// Sets aside the words of `prose` that are names or borrowed terms rather than the user's own
    /// language: in a text that mixes Latin letters with another script, the words of the script
    /// with fewer words; words with a digit or an inner capital ("s25", "TypeScript"); and words
    /// capitalised after the first. Text without any lowercase letter keeps its capitalised words.
    ///
    /// What remains reads as a sentence when it has two words and the question has a question or
    /// exclamation mark, when it has `sentenceWords` words, or when it is written in a script only
    /// one language uses. Two Han characters count as one word.
    static func outline(_ prose: String) -> Outline {
        let words = prose.split(separator: " ").map(String.init).filter { $0.contains(where: \.isLetter) }
        func allLatin(_ word: String) -> Bool { word.allSatisfy { !$0.isLetter || isLatin($0) } }
        let latinWords = words.filter(allLatin).count
        let latinText = latinWords > words.count - latinWords
        let cased = prose.contains(where: \.isLowercase)
        var count = 0
        var ownScript = false
        var kept: [String] = []
        for (index, word) in words.enumerated() {
            let own: String
            if latinText {
                guard allLatin(word) else { continue }
                own = word
            } else {
                own = String(word.filter { !($0.isLetter && isLatin($0)) })
                guard own.contains(where: \.isLetter) else { continue }
            }
            let packed = own.filter(isUnspaced).count
            if packed > 0 {
                count += (packed + 1) / 2
                if own.contains(where: isUnspacedOwnScript) { ownScript = true }
                kept.append(own)
                continue
            }
            let letters = own.filter(\.isLetter)
            let capitalised = letters.dropFirst().contains(where: \.isUppercase) || (index > 0 && letters.first?.isUppercase == true)
            if own.contains(where: \.isNumber) || (cased && capitalised) { continue }
            count += 1
            kept.append(own)
        }
        return Outline(
            skeleton: kept == words ? prose : kept.joined(separator: " "),
            sentence: ownScript || count >= sentenceWords || (count >= 2 && prose.contains(where: sentenceMarks.contains))
        )
    }

    // MARK: Prose

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    private static let markup: [(NSRegularExpression, String)] = [
        (regex(#"(?s)(```|~~~).*?(?:\1|\z)"#), " "),
        (regex(#"`[^`\n]*`"#), " "),
        (regex(#"!?\[([^\]]*)]\([^)]*\)"#), "$1"),
        (regex(#"(?:https?://|www\.)\S+"#), " "),
        (regex(#"\[\d+(?:\s*[,–-]\s*\d+)*]"#), " "),
        (regex(#"<[^>\n]{1,80}>"#), " "),
        (regex(#"[#*_~|>`\\]+"#), " "),
        (regex(#"\s+"#), " "),
    ]

    /// `markdown` without what says nothing about the language it is written in: code, URLs, link
    /// targets, citation markers, HTML tags and Markdown punctuation. A code fence still open at the
    /// end (a stream cut mid-block) is dropped to the end.
    static func prose(_ markdown: String) -> String {
        var text = markdown
        for (pattern, template) in markup {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
