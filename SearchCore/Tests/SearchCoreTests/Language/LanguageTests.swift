import XCTest
@testable import SearchCore

/// Port of the Android LanguagesTest.
final class LanguagesTests: XCTestCase {
    func testCodes() {
        XCTAssertEqual(["pt-BR", "zh-Hant-TW", "hi-Latn", "EN_us", "fil", "iw-IL", "in", "tl"].map(Languages.primary),
                       ["pt", "zh", "hi", "en", "fil", "he", "id", "fil"])
        for tag in ["und", "", "x-private", "12"] { XCTAssertNil(Languages.primary(tag), tag) }
    }

    func testRelativesAndLookAlikes() {
        for (a, b) in [("nb", "da"), ("no", "nn"), ("id", "ms"), ("hr", "sr"), ("zh", "yue")] { XCTAssertTrue(Languages.same(a, b)) }
        for (a, b) in [("pt", "es"), ("sv", "da"), ("uk", "ru"), ("gl", "pt")] { XCTAssertFalse(Languages.same(a, b)) }
        XCTAssertTrue(Languages.supports("gl", "pt"))
        XCTAssertFalse(Languages.supports("pt", "gl"))
    }

    func testALanguageIsDescribedByItsEnglishNameItsOwnNameAndItsCode() {
        XCTAssertEqual(["pt", "ja", "de", "en"].map(Languages.describe),
                       ["Portuguese (português, pt)", "Japanese (日本語, ja)", "German (Deutsch, de)", "English (en)"])
    }

    func testALanguageNameIsFoundAsAWholeWord() {
        XCTAssertTrue(Languages.namesLanguage("Explain quantum computing in Spanish", in: []))
        XCTAssertTrue(Languages.namesLanguage("translate \"good morning\" to JAPANESE, please", in: []))
        XCTAssertFalse(Languages.namesLanguage("What is the capital of Germany?", in: []))
        XCTAssertFalse(Languages.namesLanguage("How do lithium-ion batteries degrade over time?", in: []))
        XCTAssertFalse(Languages.namesLanguage("Was heißt danke auf Japanisch?", in: []))
        XCTAssertTrue(Languages.namesLanguage("Was heißt danke auf Japanisch?", in: ["de"]))
        XCTAssertTrue(Languages.namesLanguage("Responde em inglês, por favor", in: ["fr", "pt"]))
        XCTAssertTrue(Languages.namesLanguage("この記事を英語で要約して", in: ["ja"]))
        XCTAssertTrue(Languages.namesLanguage("请用中文回答", in: ["zh"]))
        XCTAssertFalse(Languages.namesLanguage("東京の天気は？", in: ["ja"]))
        XCTAssertFalse(Languages.namesLanguage("¿A dónde ha ido el dinero?", in: ["es"]))
    }

    func testProseDropsCodeLinksCitationsAndMarkup() {
        let markdown = """
        ## Visão geral

        As **baterias** degradam-se com o tempo [1][2, 3] — veja [este guia](https://example.com/guide?x=1) e https://example.org/a.

        ```kotlin
        val battery = Battery(capacity = 100) // the capacity fades
        ```

        Use `battery.health()` para medir. <br> | Ciclos | Capacidade |
        """
        XCTAssertEqual(Languages.prose(markdown),
                       "Visão geral As baterias degradam-se com o tempo — veja este guia e Use para medir. Ciclos Capacidade")
        XCTAssertEqual(Languages.prose("Exemplo:\n\n```python\nprint('the quick brown fox')\n"), "Exemplo:")
    }

    func testNamesAndTermsAreSetAsideFromAQuestion() {
        let expected = [
            "Quem é Taylor Swift?": "Quem é",
            "Quelle est la capitale de l'Australie ?": "Quelle est la capitale de",
            "quanto custa um iPhone 17 no Brasil": "quanto custa um no",
            "Wie installiere ich Docker auf Ubuntu 24?": "Wie installiere ich auf",
            "Giorgia Meloni": "Giorgia",
            "iphone 17 pro max": "iphone 17 pro max",
            "QUAL É A CAPITAL DO BRASIL": "QUAL É A CAPITAL DO BRASIL",
            "Как установить Docker на Ubuntu?": "Как установить на",
            "TypeScriptとは何ですか": "とは何ですか",
            "TypeScript क्या है?": "क्या है?",
            "What does 日本 mean?": "What does mean?",
        ]
        for (question, skeleton) in expected { XCTAssertEqual(Languages.outline(question).skeleton, skeleton) }
    }

    func testWhatReadsAsASentence() {
        for text in ["e o preço?", "¿Quién es Lionel Messi?", "como renovar meu passaporte", "中国的首都是哪里", "北京天气？", "東京の天気", "서울 부산"] {
            XCTAssertTrue(Languages.outline(text).sentence, text)
        }
        for text in ["como tirar passaporte", "rio de janeiro", "Angela Merkel?", "Luiz Inácio Lula da Silva", "iphone 17 pro max",
                     "Wetter", "村上春樹", "北京 上海"] {
            XCTAssertFalse(Languages.outline(text).sentence, text)
        }
    }

    func testTheDirectiveNamesTheLanguage() {
        var request = AskRequest(query: "Qual é a capital de Portugal?", provider: nil, language: answerIn("pt"))
        XCTAssertTrue(LanguageDirective.answer(request).hasPrefix("Language: write the entire answer in Portuguese (português, pt), "))
        XCTAssertNil(LanguageDirective.lead(request))
        request.languageRetry = true
        XCTAssertEqual(LanguageDirective.lead(request)?.hasPrefix("Important: write the entire answer in Portuguese (português, pt) unless"), true)
        request.language = guessed("pt", "en")
        XCTAssertTrue(LanguageDirective.answer(request).hasSuffix("or is itself a full sentence clearly written in that other language."))
    }
}

/// Scripted per exact text; anything else is undetermined.
private struct FakeDetector: LanguageDetector {
    var known: [String: [LanguageCandidate]]
    func detect(_ text: String) -> [LanguageCandidate] { known[text] ?? [] }
}

/// Port of the Android AnswerLanguageResolverTest.
final class AnswerLanguageResolverTests: XCTestCase {
    private func resolve(_ query: String, _ known: [String: [LanguageCandidate]], device: [String], history: [String] = []) -> AnswerLanguage {
        let turns = history.map { Turn(id: $0, query: $0, mode: .search, focus: .web, createdAt: 0) }
        return AnswerLanguageResolver(reader: LanguageReader(detector: FakeDetector(known: known))) { device }.resolve(query, history: turns)
    }

    private func c(_ code: String, _ confidence: Double) -> LanguageCandidate { LanguageCandidate(code, confidence) }

    func testAClearQuestionSetsTheLanguageWhateverTheDeviceLanguage() {
        let question = "Como funciona a fotossíntese nas plantas?"
        XCTAssertEqual(resolve(question, [question: [c("pt-BR", 0.89), c("gl", 0.09)]], device: ["en-US", "de-DE"]), answerIn("pt"))
        let lower = "qual é a capital da austrália?"
        XCTAssertEqual(resolve(lower, [lower: [c("pt", 0.74), c("gl", 0.13)]], device: ["en-US"]), answerIn("pt"))
    }

    func testKeywordsAndNamesFallBackToTheDeviceLanguage() {
        XCTAssertEqual(resolve("capital austrália", ["capital austrália": [c("pt", 0.74), c("gl", 0.13)]], device: ["en-US"]), guessed("en", "pt", "gl"))
        XCTAssertEqual(resolve("Giorgia Meloni", ["Giorgia Meloni": [c("it", 0.97)]], device: ["de-DE"]), guessed("de", "it"))
        XCTAssertEqual(resolve("precio bitcoin hoy", ["precio bitcoin hoy": [c("en", 0.62), c("es", 0.24)]], device: ["de-DE", "es-MX"]),
                       guessed("es", "de", "en"))
        XCTAssertEqual(resolve("tesla", [:], device: ["und"]).code, "en")
    }

    func testAMiddlingScoreWithAnUnrelatedDoubtStaysUndetermined() {
        let question = "como instalar o docker no ubuntu?"
        let known = [question: [c("es", 0.76), c("pt", 0.18), c("gl", 0.04)]]
        XCTAssertEqual(resolve(question, known, device: ["en-US"]), guessed("en", "es", "pt"))
        XCTAssertEqual(resolve(question, known, device: ["pt-BR"]), guessed("pt", "es"))
    }

    func testANameDoesNotDecideTheLanguageOfTheSentenceAroundIt() {
        XCTAssertEqual(resolve("Quem é Taylor Swift?", ["Quem é Taylor Swift?": [c("en", 0.87)], "Quem é": [c("pt", 0.97)]], device: ["en-US"]),
                       answerIn("pt"))
        XCTAssertEqual(resolve("und der Preis?", ["und der Preis?": [c("de", 0.99)], "und der": [c("de", 0.41), c("da", 0.32)]], device: ["fr-FR"]),
                       answerIn("de"))
    }

    func testAShortQueryTakesTheMostRecentEarlierLanguage() {
        let known = ["what is the capital of portugal?": [c("en", 0.99)], "wie viele menschen leben dort?": [c("de", 0.99)],
                     "Tejo": [c("es", 0.4), c("pt", 0.3), c("it", 0.05)]]
        XCTAssertEqual(resolve("Tejo", known, device: ["fr-FR", "en-GB"],
                               history: ["what is the capital of portugal?", "wie viele menschen leben dort?", "Lisboa"]),
                       guessed("de", "fr", "en", "es", "pt"))
    }

    func testRelativesShareTheirConfidenceAndTakeTheDeviceName() {
        let danish = "hvor mange mennesker bor der i byen?"
        XCTAssertEqual(resolve(danish, [danish: [c("da", 0.58), c("no", 0.41)]], device: ["en-US"]), answerIn("da"))
        let croatian = "koliko ljudi živi u gradu?"
        XCTAssertEqual(resolve(croatian, [croatian: [c("hr", 0.56), c("bs", 0.43)]], device: ["en-US", "sr-Latn-RS"]), answerIn("sr"))
    }

    func testANamedLanguageIsReported() {
        let language = resolve("resumo em inglês", [:], device: ["pt-PT"])
        XCTAssertTrue(language.namesLanguage)
        XCTAssertEqual(language.code, "pt")
    }

    #if canImport(NaturalLanguage)
    func testTheSystemDetectorReadsPlainQuestions() {
        let resolver = AnswerLanguageResolver(reader: LanguageReader(detector: SystemLanguageDetector())) { ["en-US"] }
        for (question, code) in ["Como funciona a fotossíntese nas plantas verdes?": "pt", "What is the tallest mountain in Europe?": "en",
                                 "¿Cuáles son los mejores libros de historia de España?": "es", "Wie funktioniert eigentlich eine Wärmepumpe im Winter?": "de"] {
            XCTAssertEqual(resolver.resolve(question, history: []), answerIn(code), question)
        }
    }
    #endif
}

/// Reads the language off a marker word; text without one is undetermined.
private struct MarkerDetector: LanguageDetector {
    func detect(_ text: String) -> [LanguageCandidate] {
        if text.contains("Lisboa") { return [LanguageCandidate("pt", 0.99)] }
        if text.contains("Lisbon") { return [LanguageCandidate("en", 0.99)] }
        if text.contains("Tejo") { return [LanguageCandidate("es", 0.55), LanguageCandidate("pt", 0.44)] }
        return []
    }
}

private final class ScriptedAnswers: SearchBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [([AnswerEvent], SearchError?)]
    private var _requests: [AskRequest] = []
    var requests: [AskRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    init(_ scripts: [([AnswerEvent], SearchError?)]) { self.scripts = scripts }

    func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        lock.lock()
        _requests.append(request)
        let (events, failure) = scripts.removeFirst()
        lock.unlock()
        return answerStream { emit in
            events.forEach(emit)
            if let failure { throw failure }
        }
    }

    func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] { [] }
}

/// Port of the Android LanguageGuardBackendTest.
final class LanguageGuardBackendTests: XCTestCase {
    private let a = Source(url: "https://a.example/one", title: "A")
    private let b = Source(url: "https://b.example/two", title: "B")
    private let portuguese = "Lisboa é a capital de Portugal e a maior cidade do país. "
        + "Fica na margem norte do estuário do rio, junto ao oceano Atlântico, e é o centro político e económico do país."
    private let english = "Lisbon is the capital of Portugal and the largest city in the country. "
        + "It lies on the northern bank of the river estuary, by the Atlantic Ocean, and is its political centre."
    private let englishQuestions = AnswerEvent.related(["How many people live in Lisbon?", "What is the weather like through the year?"])
    private let portugueseQuestions = AnswerEvent.related(["Quantos habitantes tem Lisboa?", "Qual é o clima da cidade ao longo do ano?"])

    private func run(_ backend: ScriptedAnswers, _ language: AnswerLanguage = answerIn("pt")) async -> ([AnswerEvent], SearchError?) {
        let guarded = LanguageGuardBackend(backend: backend, reader: LanguageReader(detector: MarkerDetector()))
        var events: [AnswerEvent] = []
        do {
            for try await event in guarded.ask(AskRequest(query: "Qual é a capital de Portugal?", provider: nil, language: language)) { events.append(event) }
            return (events, nil)
        } catch { return (events, error as? SearchError) }
    }

    func testTextIsHeldUntilTheFirstWindowThenStreams() async {
        let backend = ScriptedAnswers([([.status("Searching"), .textDelta(String(portuguese.prefix(60))), .sources([a]),
                                         .textDelta(String(portuguese.dropFirst(60))), .textDelta(" Mais."), portugueseQuestions], nil)])
        let (events, _) = await run(backend)
        XCTAssertEqual(events, [.status("Searching"), .sources([a]), .textDelta(portuguese), .textDelta(" Mais."), portugueseQuestions])
    }

    func testAnAnswerInAnotherLanguageIsDiscardedAndAskedForOnceMore() async {
        let backend = ScriptedAnswers([
            ([.status("Searching the web"), .sources([a]), englishQuestions, .textDelta(english), .textDelta(" More.")], nil),
            ([.status("Searching the web"), .sources([b]), .textDelta(portuguese), portugueseQuestions], nil),
        ])
        let (events, _) = await run(backend)
        XCTAssertEqual(events, [
            .status("Searching the web"), .sources([a]), .sources([]),
            .status("The answer came back in English, not Portuguese. Asking again from the start"),
            .status("Asking again in Portuguese · Searching the web"),
            .sources([b]), .textDelta(portuguese), portugueseQuestions,
        ])
        XCTAssertEqual(backend.requests.map(\.languageRetry), [false, true])
    }

    func testTheSecondAttemptIsShownWhateverItsLanguage() async {
        let backend = ScriptedAnswers([([.textDelta(english)], nil), ([.textDelta("Lisbon "), .textDelta(english), englishQuestions], nil)])
        let (events, _) = await run(backend)
        XCTAssertEqual(Array(events.dropFirst(2)), [.textDelta("Lisbon "), .textDelta(english)])
        XCTAssertEqual(backend.requests.count, 2)
    }

    func testWhatPassesUnchecked() async {
        let code = "```kotlin\n" + String(repeating: "val city = \"Lisbon\" // the capital of the country, on the river estuary\n", count: 4) + "```\n\n"
        var named = answerIn("pt")
        named.namesLanguage = true
        let cases: [([AnswerEvent], AnswerLanguage, [AnswerEvent])] = [
            ([.textDelta("Lisbon, since 1255.")], answerIn("pt"), [.textDelta("Lisbon, since 1255.")]),
            ([.textDelta(String(repeating: "Tejo ", count: 40))], answerIn("pt"), [.textDelta(String(repeating: "Tejo ", count: 40))]),
            ([.textDelta(english)], guessed("pt", "de", "en"), [.textDelta(english)]),
            ([.textDelta(english), englishQuestions], named, [.textDelta(english), englishQuestions]),
            ([.sources([a]), .appText(english)], answerIn("pt"), [.sources([a]), .appText(english)]),
            ([.textDelta(code), .textDelta(portuguese)], answerIn("pt"), [.textDelta(code + portuguese)]),
            ([.textDelta(portuguese), englishQuestions], answerIn("pt"), [.textDelta(portuguese)]),
        ]
        for (index, (script, language, expected)) in cases.enumerated() {
            let backend = ScriptedAnswers([(script, nil)])
            let (events, failure) = await run(backend, language)
            XCTAssertEqual(events, expected, "case \(index)")
            XCTAssertNil(failure)
        }
    }

    func testFailuresKeepTheTextThatHadArrived() async {
        let slow = SearchError(.rateLimited, "Slow down.")
        let first = await run(ScriptedAnswers([([.textDelta("Lisboa é")], slow)]))
        XCTAssertEqual(first.0, [.textDelta("Lisboa é")])
        XCTAssertEqual(first.1, slow)
        let second = await run(ScriptedAnswers([([.textDelta(english)], nil), ([], slow)]))
        XCTAssertEqual(second.1, slow)
    }
}
