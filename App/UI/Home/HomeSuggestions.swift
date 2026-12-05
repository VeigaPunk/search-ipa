/// A question offered on the empty home screen; tapping it asks it straight away.
struct HomeSuggestion: Hashable {
    let text: String
    /// SF Symbol name.
    let symbol: String

    /// Curated starters spanning science, tech, money, travel, history, code, space and books.
    static let all: [HomeSuggestion] = [
        HomeSuggestion(text: "Why is the ocean salty when rivers aren't?", symbol: "flask"),
        HomeSuggestion(text: "How do large language models actually work?", symbol: "cpu"),
        HomeSuggestion(text: "Index funds vs. ETFs: what's the real difference?", symbol: "chart.line.uptrend.xyaxis"),
        HomeSuggestion(text: "Plan a three-day food trip to Lisbon", symbol: "airplane"),
        HomeSuggestion(text: "What really caused the fall of the Roman Empire?", symbol: "scroll"),
        HomeSuggestion(text: "Kotlin coroutines vs. threads, explained simply", symbol: "chevron.left.forwardslash.chevron.right"),
        HomeSuggestion(text: "What has the James Webb telescope discovered so far?", symbol: "moon.stars"),
        HomeSuggestion(text: "The best science fiction novels of the last decade", symbol: "books.vertical"),
    ]
}
