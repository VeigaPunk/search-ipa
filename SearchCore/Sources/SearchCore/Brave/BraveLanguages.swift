import Foundation

/// The languages Brave takes, and what the app itself writes into a Brave answer.
struct BraveLanguages: Sendable {
    /// What the app writes into an answer, in one language.
    struct AppText: Sendable {
        var knowledgeGaps: String
        var fallbackIntro: String
        var fallbackNoResults: String
    }

    /// BCP-47 tag of the device language. An answer language is a bare code; where Brave only lists
    /// regional forms of it (Portuguese, Chinese), the device picks the form when it is set to that language.
    let deviceTag: @Sendable () -> String

    /// `language` for the Answers call: Brave then writes in it instead of detecting a language from
    /// the message. Nil for a language Brave does not list, and when the question names a language,
    /// which the field would overrule; the message's last line covers both.
    static func answerLanguage(_ request: AskRequest) -> String? {
        let code = request.language.code
        return !request.language.namesLanguage && (searchLanguages.contains(code) || ["pt", "zh", "no"].contains(code)) ? code : nil
    }

    /// `search_lang` value for an answer-language `code`; nil when Brave's enum has none for it.
    func searchLanguage(_ code: String) -> String? {
        switch code {
        case "pt": return deviceSubtags(for: "pt").contains("PT") ? "pt-pt" : "pt-br"
        case "zh": return isTraditionalChinese ? "zh-hant" : "zh-hans"
        case "no", "nn": return "nb"
        default: return Self.searchLanguages.contains(code) ? code : nil
        }
    }

    /// Nil when the app has no translation for `code`.
    func appText(_ code: String) -> AppText? {
        Self.texts[code == "zh" && isTraditionalChinese ? "zh-hant" : code]
    }

    /// Script and region of the device language when it is `code`; empty otherwise.
    private func deviceSubtags(for code: String) -> [String] {
        let parts = deviceTag().split { $0 == "-" || $0 == "_" }.map(String.init)
        return parts.first?.lowercased() == code ? Array(parts.dropFirst()) : []
    }

    private var isTraditionalChinese: Bool {
        let subtags = deviceSubtags(for: "zh")
        if let script = subtags.first(where: { $0.count == 4 }) { return script == "Hant" }
        return subtags.contains { ["TW", "HK", "MO"].contains($0) }
    }

    /// Languages Brave's `search_lang` enum lists under the code the app resolves. Portuguese and
    /// Chinese are in it in regional forms only and Norwegian as `nb`.
    private static let searchLanguages: Set<String> = [
        "ar", "eu", "bn", "bg", "ca", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "gl", "de", "el",
        "gu", "he", "hi", "hu", "is", "it", "ja", "kn", "ko", "lv", "lt", "ms", "ml", "mr", "nb", "pl",
        "pa", "ro", "ru", "sr", "sk", "sl", "es", "sv", "ta", "te", "th", "tr", "uk", "vi",
    ]

    static let english = AppText(
        knowledgeGaps: "Knowledge gaps",
        fallbackIntro: "Your Brave Search API key's plan doesn't include Answers, so here are the top search results instead.",
        fallbackNoResults: "Brave Search found no results for this question."
    )

    /// By answer-language code; "zh" is Simplified Chinese. "Answers" is Brave's product name.
    private static let texts: [String: AppText] = [
        "en": english,
        "es": AppText(
            knowledgeGaps: "Lagunas de conocimiento",
            fallbackIntro: "El plan de tu clave de API de Brave Search no incluye Answers, así que aquí tienes los principales resultados de búsqueda.",
            fallbackNoResults: "Brave Search no encontró resultados para esta pregunta."
        ),
        "pt": AppText(
            knowledgeGaps: "Lacunas de conhecimento",
            fallbackIntro: "O plano da sua chave de API do Brave Search não inclui o Answers, por isso aqui estão os principais resultados de pesquisa.",
            fallbackNoResults: "O Brave Search não encontrou resultados para esta pergunta."
        ),
        "fr": AppText(
            knowledgeGaps: "Lacunes de connaissances",
            fallbackIntro: "Le forfait de votre clé API Brave Search n'inclut pas Answers ; voici donc les principaux résultats de recherche.",
            fallbackNoResults: "Brave Search n'a trouvé aucun résultat pour cette question."
        ),
        "de": AppText(
            knowledgeGaps: "Wissenslücken",
            fallbackIntro: "Der Tarif Ihres Brave-Search-API-Schlüssels umfasst Answers nicht, daher sehen Sie hier stattdessen die besten Suchergebnisse.",
            fallbackNoResults: "Brave Search hat zu dieser Frage keine Ergebnisse gefunden."
        ),
        "it": AppText(
            knowledgeGaps: "Lacune di conoscenza",
            fallbackIntro: "Il piano della tua chiave API di Brave Search non include Answers, quindi ecco i principali risultati di ricerca.",
            fallbackNoResults: "Brave Search non ha trovato risultati per questa domanda."
        ),
        "nl": AppText(
            knowledgeGaps: "Kennishiaten",
            fallbackIntro: "Het abonnement van je Brave Search API-sleutel bevat geen Answers, dus hier zijn de beste zoekresultaten.",
            fallbackNoResults: "Brave Search heeft geen resultaten gevonden voor deze vraag."
        ),
        "pl": AppText(
            knowledgeGaps: "Luki w wiedzy",
            fallbackIntro: "Plan Twojego klucza API Brave Search nie obejmuje Answers, dlatego poniżej znajdują się najlepsze wyniki wyszukiwania.",
            fallbackNoResults: "Brave Search nie znalazł wyników dla tego pytania."
        ),
        "ru": AppText(
            knowledgeGaps: "Пробелы в знаниях",
            fallbackIntro: "Тариф вашего ключа API Brave Search не включает Answers, поэтому вот лучшие результаты поиска.",
            fallbackNoResults: "Brave Search не нашёл результатов по этому вопросу."
        ),
        "tr": AppText(
            knowledgeGaps: "Bilgi boşlukları",
            fallbackIntro: "Brave Search API anahtarınızın planı Answers'ı içermiyor; bunun yerine en iyi arama sonuçları aşağıda.",
            fallbackNoResults: "Brave Search bu soru için sonuç bulamadı."
        ),
        "ar": AppText(
            knowledgeGaps: "فجوات معرفية",
            fallbackIntro: "خطة مفتاح Brave Search API الخاص بك لا تتضمن Answers، لذا إليك أهم نتائج البحث بدلاً من ذلك.",
            fallbackNoResults: "لم يعثر Brave Search على نتائج لهذا السؤال."
        ),
        "hi": AppText(
            knowledgeGaps: "जानकारी की कमियाँ",
            fallbackIntro: "आपकी Brave Search API कुंजी के प्लान में Answers शामिल नहीं है, इसलिए इसके बजाय शीर्ष खोज परिणाम यहाँ दिए गए हैं।",
            fallbackNoResults: "Brave Search को इस प्रश्न के लिए कोई परिणाम नहीं मिला।"
        ),
        "ja": AppText(
            knowledgeGaps: "不明な点",
            fallbackIntro: "お使いの Brave Search API キーのプランには Answers が含まれていないため、代わりに上位の検索結果を表示します。",
            fallbackNoResults: "Brave Search では、この質問に対する結果が見つかりませんでした。"
        ),
        "ko": AppText(
            knowledgeGaps: "확인되지 않은 부분",
            fallbackIntro: "사용 중인 Brave Search API 키의 요금제에 Answers가 포함되어 있지 않아 대신 상위 검색 결과를 표시합니다.",
            fallbackNoResults: "Brave Search에서 이 질문에 대한 결과를 찾지 못했습니다."
        ),
        "zh": AppText(
            knowledgeGaps: "知识空白",
            fallbackIntro: "你的 Brave Search API 密钥所属套餐不包含 Answers，因此改为显示排名靠前的搜索结果。",
            fallbackNoResults: "Brave Search 未找到与此问题相关的结果。"
        ),
        "zh-hant": AppText(
            knowledgeGaps: "知識空白",
            fallbackIntro: "你的 Brave Search API 金鑰所屬方案不包含 Answers，因此改為顯示排名最前的搜尋結果。",
            fallbackNoResults: "Brave Search 找不到與此問題相關的結果。"
        ),
    ]

    /// Every translation of the notice, to recognise a digest that carried it.
    static let introTexts: [String] = texts.values.map(\.fallbackIntro)
}
