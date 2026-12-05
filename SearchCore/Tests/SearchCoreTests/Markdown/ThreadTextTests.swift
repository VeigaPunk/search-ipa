import XCTest
@testable import SearchCore

/// Ported from the Android ProviderNotesTest and DiscoverViewModelTest.
final class ThreadTextTests: XCTestCase {
    private func turn(_ id: String, _ provider: Provider?, answer: String = "An answer.", status: TurnStatus = .complete) -> Turn {
        Turn(id: id, query: "Q\(id)", mode: .search, focus: .web, createdAt: 0, answer: answer, status: status, provider: provider)
    }

    private func thread(_ turns: Turn...) -> SearchThread {
        SearchThread(id: "t", title: "T", turns: turns, createdAt: 0, updatedAt: 0)
    }

    func testTheFooterNamesAKnownProvider() {
        XCTAssertEqual(ThreadNotes.answeredLabel(mode: .search, provider: .exa, saved: true), "Exa · Search")
        XCTAssertEqual(ThreadNotes.answeredDescription(mode: .search, provider: .exa, saved: true), "Answered by Exa · Search mode")
        XCTAssertEqual(ThreadNotes.answeredLabel(mode: .search, provider: nil, saved: true), "Search")
        XCTAssertEqual(ThreadNotes.answeredDescription(mode: .search, provider: nil, saved: true), "Answered with Search mode")
    }

    func testTheFooterOfAnAnswerThatIsNotKeptSaysSo() {
        let saved = AppSettings().savesHistory(.brave)
        XCTAssertEqual(ThreadNotes.answeredLabel(mode: .search, provider: .brave, saved: saved), "Brave Search · Search · not saved")
        XCTAssertEqual(ThreadNotes.answeredDescription(mode: .search, provider: .brave, saved: saved),
                       "Answered by Brave Search · Search mode · not saved")
    }

    func testFollowUpNotice() {
        XCTAssertNil(ThreadNotes.followUpNotice(thread(turn("1", .brave), turn("2", .exa)), active: .exa))
        XCTAssertEqual(ThreadNotes.followUpNotice(thread(turn("1", .exa), turn("2", .brave)), active: .exa),
                       "Your next question goes to Exa. Earlier answers are not sent to it.")
        XCTAssertEqual(ThreadNotes.followUpNotice(thread(turn("1", nil)), active: .parallel),
                       "Your next question goes to Parallel. Earlier answers are not sent to it.")
        let unanswered = thread(turn("1", .brave, answer: "", status: .failed), turn("2", .brave, answer: "Partial", status: .streaming))
        XCTAssertNil(ThreadNotes.followUpNotice(unanswered, active: .exa))
        XCTAssertNil(ThreadNotes.followUpNotice(thread(turn("1", .brave)), active: nil))
        // The last answered turn decides, not a later one without an answer.
        XCTAssertNil(ThreadNotes.followUpNotice(thread(turn("1", .exa), turn("2", .brave, answer: "", status: .failed)), active: .exa))
    }

    func testStoryQuestionReadsNaturally() {
        XCTAssertEqual(DiscoverText.storyQuestion(DiscoverItem(title: "  Astronomers map the largest\nknown structure.  ", url: "https://nature.com/a")),
                       "Tell me about: Astronomers map the largest known structure")
        XCTAssertEqual(DiscoverText.storyQuestion(DiscoverItem(title: "EU agrees on USB-C for laptops | The Verge", url: "https://theverge.com/a")),
                       "Tell me about: EU agrees on USB-C for laptops")
        XCTAssertEqual(DiscoverText.storyQuestion(DiscoverItem(title: " ", url: "https://www.theverge.com/a")), "Tell me about: theverge.com")
    }
}
